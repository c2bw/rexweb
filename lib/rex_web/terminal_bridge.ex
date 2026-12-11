defmodule RexWeb.TerminalBridge do
  @moduledoc """
  Per-terminal-attachment bridge process bridging a single browser WebSocket to
  a dedicated `RexEx` client and terminal data stream.

  Design invariants:
  - Owns a dedicated `RexEx` client so every browser attach receives a fresh
    `starts_at: :beginning` `GHOSTSNP` snapshot and independent size/focus ownership.
  - Never destroys the underlying Rex session on disconnect or crash.
  - Enforces end-to-end backpressure: `RexEx.Terminals.ack_stream/2` is called
    ONLY after the browser acknowledges rendering all frames produced from that
    upstream chunk.
  - Enforces bounded outstanding output bytes and ack deadlines; on overflow or
    timeout, closes explicitly rather than silently dropping terminal bytes.
  """

  use GenServer

  alias RexWeb.{Config, HostRegistry, TerminalStreamParser}

  @snapshot_chunk_size 64 * 1024

  defstruct [
    :backend,
    :socket_pid,
    :socket_mon,
    :host_id,
    :host_revision,
    :rex_session_id,
    :block_id,
    :writable,
    :generation,
    :client,
    :client_mon,
    :target,
    :subscription,
    :sub_ref,
    :parser,
    :ack_timer_ref,
    :snapshot_seq,
    :snapshot_timer,
    stream_closed?: false,
    next_seq: 1,
    acked_seq: 0,
    outstanding_bytes: 0,
    # Queue of {last_sequence, live_bytes, deadline}
    inflight: :queue.new()
  ]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  def browser_ack(bridge, seq) when is_integer(seq) and seq >= 0 do
    GenServer.cast(bridge, {:browser_ack, seq})
  end

  def send_input(bridge, data) when is_binary(data) do
    GenServer.call(bridge, {:send_input, data}, 5_000)
  end

  def send_paste(bridge, text) when is_binary(text) do
    GenServer.call(bridge, {:send_paste, text}, 5_000)
  end

  def request_resize(bridge, cols, rows, opts \\ []) do
    GenServer.call(bridge, {:request_resize, cols, rows, opts}, 5_000)
  end

  def set_writable(bridge, writable) when is_boolean(writable) do
    GenServer.cast(bridge, {:set_writable, writable})
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    socket_pid = Keyword.fetch!(opts, :socket_pid)
    socket_mon = Process.monitor(socket_pid)
    :ok = HostRegistry.subscribe()

    state = %__MODULE__{
      backend: Keyword.get(opts, :backend, Config.rex_backend()),
      socket_pid: socket_pid,
      socket_mon: socket_mon,
      host_id: Keyword.get(opts, :host_id, "local"),
      host_revision: opts[:host_revision],
      rex_session_id: Keyword.fetch!(opts, :rex_session_id),
      block_id: Keyword.fetch!(opts, :block_id),
      writable: Keyword.get(opts, :writable, true),
      generation: Keyword.fetch!(opts, :generation),
      snapshot_timer: :erlang.start_timer(Config.limit(:snapshot_timeout_ms), self(), :snapshot)
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case HostRegistry.connection_opts(state.host_id) do
      {:ok, client_opts, revision}
      when is_nil(state.host_revision) or revision == state.host_revision ->
        case state.backend.start_client(client_opts) do
          {:ok, client} ->
            connect(%{
              state
              | client: client,
                client_mon: Process.monitor(client),
                host_revision: revision
            })

          {:error, reason} ->
            connect_failed(state, reason)
        end

      {:error, reason} ->
        connect_failed(state, reason)

      {:ok, _, _} ->
        connect_failed(state, :host_reconfigured)
    end
  end

  defp connect(%{backend: backend, client: client} = state) do
    with :ok <- backend.await_ready(client, timeout: 5_000),
         {:ok, target} <- backend.bind_target(client, state.rex_session_id, state.block_id),
         {:ok, size_info} <- safe_terminal_size(backend, client, target),
         {:ok, {_owner, ref} = sub} <- backend.subscribe_stream(client, target, credit: 16) do
      send(
        state.socket_pid,
        {:bridge_control,
         %{
           type: "ready",
           protocol: "rexweb.terminal.v1",
           generation: state.generation,
           writable: state.writable,
           cols: Map.get(size_info, "columns", 80),
           rows: Map.get(size_info, "rows", 24),
           cell_width_px: Map.get(size_info, "cell_width_px", 0),
           cell_height_px: Map.get(size_info, "cell_height_px", 0)
         }}
      )

      {:noreply, %{state | client: client, target: target, subscription: sub, sub_ref: ref}}
    else
      {:error, reason} ->
        connect_failed(state, reason)
    end
  end

  defp connect_failed(state, reason) do
    kind = inspect_reason(reason)

    code =
      if kind in ["not_found", "session_not_found", "block_not_found", "invalid_target"],
        do: "target_unavailable",
        else: "connect_failed"

    send(state.socket_pid, {:bridge_error, code, "Failed to attach to terminal: #{kind}"})
    {:stop, :normal, state}
  end

  @impl true
  def handle_call({:send_input, _data}, _from, %{writable: false} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:send_input, data}, _from, state) do
    max_input = Config.limit(:max_input_bytes)

    cond do
      byte_size(data) > max_input ->
        {:reply, {:error, :input_too_large}, state}

      not String.valid?(data) ->
        {:reply, {:error, :invalid_utf8}, state}

      is_nil(state.snapshot_seq) or state.acked_seq < state.snapshot_seq ->
        {:reply, {:error, :not_hydrated}, state}

      true ->
        reply = state.backend.write(state.client, state.target, data)
        {:reply, reply, state}
    end
  end

  @impl true
  def handle_call({:send_paste, _text}, _from, %{writable: false} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:send_paste, text}, _from, state) do
    max_paste = Config.limit(:max_paste_bytes)

    cond do
      byte_size(text) > max_paste ->
        {:reply, {:error, :paste_too_large}, state}

      not String.valid?(text) ->
        {:reply, {:error, :invalid_utf8}, state}

      is_nil(state.snapshot_seq) or state.acked_seq < state.snapshot_seq ->
        {:reply, {:error, :not_hydrated}, state}

      true ->
        reply = state.backend.paste(state.client, state.target, text)
        {:reply, reply, state}
    end
  end

  @impl true
  def handle_call({:request_resize, _cols, _rows, _opts}, _from, %{writable: false} = state) do
    {:reply, {:error, :read_only}, state}
  end

  def handle_call({:request_resize, cols, rows, opts}, _from, state) do
    min_c = Config.limit(:min_cols)
    max_c = Config.limit(:max_cols)
    min_r = Config.limit(:min_rows)
    max_r = Config.limit(:max_rows)

    cond do
      not is_integer(cols) or not is_integer(rows) ->
        {:reply, {:error, :invalid_dimensions}, state}

      cols < min_c or cols > max_c or rows < min_r or rows > max_r ->
        {:reply, {:error, :dimensions_out_of_range}, state}

      is_nil(state.snapshot_seq) or state.acked_seq < state.snapshot_seq ->
        {:reply, {:error, :not_hydrated}, state}

      true ->
        px_opts =
          []
          |> maybe_put_px(:cell_width_px, Keyword.get(opts, :cell_width_px))
          |> maybe_put_px(:cell_height_px, Keyword.get(opts, :cell_height_px))

        reply = state.backend.request_size(state.client, state.target, cols, rows, px_opts)
        {:reply, reply, state}
    end
  end

  @impl true
  def handle_cast({:set_writable, writable}, state) do
    send(state.socket_pid, {:bridge_control, %{type: "permission", writable: writable}})
    {:noreply, %{state | writable: writable}}
  end

  @impl true
  def handle_cast({:browser_ack, seq}, state) do
    if seq <= state.acked_seq or seq >= state.next_seq do
      # Duplicate or future ack: ignore safely (never release unacked credit)
      {:noreply, state}
    else
      {state, sdk_acks} = release_acked_inflight(%{state | acked_seq: seq}, seq, 0)

      if sdk_acks > 0 and state.subscription do
        _ = state.backend.ack_stream(state.subscription, sdk_acks)
      end

      state = update_ack_timer(state)

      if state.stream_closed? and :queue.is_empty(state.inflight),
        do: finish_stream(state),
        else: {:noreply, state}
    end
  end

  @impl true
  def handle_info(
        {:rex_ex, ref, {:ready, %{channel_nonce: nonce, starts_at: starts_at}}},
        %{sub_ref: ref, parser: nil} = state
      ) do
    if starts_at != :beginning do
      send(
        state.socket_pid,
        {:bridge_error, "late_subscriber",
         "Stream did not start at beginning; reconnect required"}
      )

      {:stop, :normal, state}
    else
      parser =
        TerminalStreamParser.new(nonce,
          starts_at: :beginning,
          max_snapshot_bytes: Config.limit(:max_snapshot_bytes)
        )

      {:noreply, %{state | parser: parser}}
    end
  end

  @impl true
  def handle_info(
        {:rex_ex, ref, {:data, bytes}},
        %{sub_ref: ref, parser: %TerminalStreamParser{} = parser} = state
      )
      when is_binary(bytes) do
    case TerminalStreamParser.feed(parser, bytes) do
      {:ok, events, new_parser} ->
        handle_parsed_events(%{state | parser: new_parser}, events)

      {:error, :snapshot_too_large} ->
        send(
          state.socket_pid,
          {:bridge_error, "snapshot_too_large",
           "Terminal snapshot exceeded configured size limit"}
        )

        {:stop, :normal, state}

      {:error, reason} ->
        send(
          state.socket_pid,
          {:bridge_error, "protocol_error", "Invalid terminal stream: #{inspect_reason(reason)}"}
        )

        {:stop, :normal, state}
    end
  end

  @impl true
  def handle_info({:rex_ex, ref, {tag, _}}, %{sub_ref: ref} = state)
      when tag in [:ready, :data, :resumed] do
    send(state.socket_pid, {:bridge_error, "protocol_error", "Unexpected Rex stream transition"})
    {:stop, :normal, state}
  end

  @impl true
  def handle_info({:rex_ex, ref, {:error, reason}}, %{sub_ref: ref} = state) do
    send(state.socket_pid, {:bridge_control, %{type: "gap", reason: inspect_reason(reason)}})
    {:stop, :normal, state}
  end

  @impl true
  def handle_info({:rex_ex, ref, :closed}, %{sub_ref: ref} = state) do
    cond do
      is_nil(state.snapshot_seq) or state.parser.buffer != <<>> ->
        send(state.socket_pid, {:bridge_control, %{type: "gap", reason: "incomplete_stream"}})
        {:stop, :normal, state}

      :queue.is_empty(state.inflight) ->
        finish_stream(state)

      true ->
        {:noreply, %{state | stream_closed?: true}}
    end
  end

  def handle_info({:timeout, ref, :snapshot}, %{snapshot_timer: ref} = state) do
    send(state.socket_pid, {:bridge_error, "snapshot_timeout", "Terminal snapshot timed out"})
    {:stop, :normal, state}
  end

  @impl true
  def handle_info({:timeout, ref, :ack}, %{ack_timer_ref: ref} = state) do
    send(
      state.socket_pid,
      {:bridge_error, "ack_timeout", "Browser failed to acknowledge terminal output in time"}
    )

    {:stop, :normal, state}
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{client_mon: mon} = state) do
    send(state.socket_pid, {:bridge_control, %{type: "gap", reason: "rex_client_stopped"}})
    {:stop, :normal, state}
  end

  @impl true
  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{socket_mon: mon} = state) do
    {:stop, :normal, state}
  end

  def handle_info(
        {:host_profile_changed, id, revision},
        %{host_id: id, host_revision: revision} = state
      ) do
    send(state.socket_pid, {:bridge_control, %{type: "gap", reason: "host_reconfigured"}})
    {:stop, :normal, state}
  end

  @impl true
  def handle_info(_other, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.ack_timer_ref, do: Process.cancel_timer(state.ack_timer_ref)
    if state.snapshot_timer, do: Process.cancel_timer(state.snapshot_timer)

    if state.subscription do
      try do
        state.backend.unsubscribe_stream(state.subscription)
      catch
        _, _ -> :ok
      end
    end

    if state.client do
      state.backend.stop_client(state.client)
    end

    :ok
  end

  # --- Helpers ---

  defp handle_parsed_events(state, events) do
    live_bytes_added =
      Enum.reduce(events, 0, fn
        {:output, bytes}, total -> total + byte_size(bytes)
        _event, total -> total
      end)

    new_outstanding = state.outstanding_bytes + live_bytes_added

    if new_outstanding > Config.limit(:max_outstanding_output_bytes) do
      send(
        state.socket_pid,
        {:bridge_error, "backpressure_overflow", "Outstanding output buffer exceeded limit"}
      )

      {:stop, :normal, state}
    else
      next_state = Enum.reduce(events, state, &forward_event/2)

      if next_state.next_seq == state.next_seq and :queue.is_empty(state.inflight) do
        _ = state.backend.ack_stream(state.subscription, 1)
        {:noreply, next_state}
      else
        deadline = System.monotonic_time(:millisecond) + Config.limit(:ack_timeout_ms)

        inflight =
          :queue.in({next_state.next_seq - 1, live_bytes_added, deadline}, state.inflight)

        next_state = %{next_state | inflight: inflight, outstanding_bytes: new_outstanding}
        {:noreply, update_ack_timer(next_state)}
      end
    end
  end

  defp forward_event({:snapshot_complete, snapshot}, state),
    do: send_snapshot_frames(state, snapshot)

  defp forward_event({:output, bytes}, state) do
    frame = <<0x02, state.next_seq::big-unsigned-64, bytes::binary>>
    send(state.socket_pid, {:bridge_binary, frame})
    %{state | next_seq: state.next_seq + 1}
  end

  defp forward_event({:metadata, meta}, state) do
    forward_metadata(state.socket_pid, meta)
    state
  end

  defp send_snapshot_frames(state, snap_bin) do
    chunks = chunk_binary(snap_bin, @snapshot_chunk_size)

    state =
      Enum.reduce(chunks, state, fn chunk, acc ->
        seq = acc.next_seq
        frame = <<0x01, seq::big-unsigned-64, chunk::binary>>
        send(acc.socket_pid, {:bridge_binary, frame})
        %{acc | next_seq: seq + 1}
      end)

    last_seq = state.next_seq - 1

    send(
      state.socket_pid,
      {:bridge_control,
       %{
         type: "snapshot_end",
         seq: Integer.to_string(last_seq),
         total_bytes: byte_size(snap_bin)
       }}
    )

    Process.cancel_timer(state.snapshot_timer)
    %{state | snapshot_seq: last_seq, snapshot_timer: nil}
  end

  defp forward_metadata(socket_pid, %{"type" => "resize"} = meta) do
    send(
      socket_pid,
      {:bridge_control,
       %{
         type: "resize",
         cols: Map.get(meta, "cols"),
         rows: Map.get(meta, "rows"),
         cell_width_px: Map.get(meta, "cell_width_px", 0),
         cell_height_px: Map.get(meta, "cell_height_px", 0),
         owner: Map.get(meta, "owner")
       }}
    )
  end

  defp forward_metadata(socket_pid, %{"type" => "theme"} = meta) do
    send(
      socket_pid,
      {:bridge_control,
       %{
         type: "theme",
         foreground: Map.get(meta, "foreground"),
         background: Map.get(meta, "background"),
         cursor: Map.get(meta, "cursor"),
         palette: Map.get(meta, "palette", []),
         scheme: Map.get(meta, "scheme")
       }}
    )
  end

  defp forward_metadata(socket_pid, %{"type" => "child_exited"} = meta) do
    send(
      socket_pid,
      {:bridge_control,
       %{
         type: "child_exited",
         exit_code: Map.get(meta, "exit_code")
       }}
    )
  end

  defp forward_metadata(_socket_pid, _unknown), do: :ok

  defp release_acked_inflight(state, ack_seq, acc_sdk_acks) do
    case :queue.out(state.inflight) do
      {{:value, {chunk_last_seq, bytes, _deadline}}, rest} when chunk_last_seq <= ack_seq ->
        next_state = %{
          state
          | inflight: rest,
            outstanding_bytes: max(state.outstanding_bytes - bytes, 0)
        }

        release_acked_inflight(next_state, ack_seq, acc_sdk_acks + 1)

      _ ->
        {state, acc_sdk_acks}
    end
  end

  defp update_ack_timer(state) do
    if state.ack_timer_ref, do: Process.cancel_timer(state.ack_timer_ref)

    case :queue.peek(state.inflight) do
      :empty ->
        %{state | ack_timer_ref: nil}

      {:value, {_seq, _bytes, deadline}} ->
        ref = :erlang.start_timer(deadline, self(), :ack, [{:abs, true}])
        %{state | ack_timer_ref: ref}
    end
  end

  defp finish_stream(state) do
    send(state.socket_pid, {:bridge_control, %{type: "closed", reason: "upstream_closed"}})
    {:stop, :normal, state}
  end

  defp safe_terminal_size(backend, client, target) do
    case backend.terminal_size(client, target) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:ok, %{}}
    end
  end

  defp chunk_binary(bin, max_size) when byte_size(bin) <= max_size, do: [bin]

  defp chunk_binary(bin, max_size) do
    <<head::binary-size(^max_size), tail::binary>> = bin
    [head | chunk_binary(tail, max_size)]
  end

  defp maybe_put_px(opts, key, val) when is_integer(val) and val > 0 and val <= 256 do
    Keyword.put(opts, key, val)
  end

  defp maybe_put_px(opts, _key, _val), do: opts

  defp inspect_reason(%{kind: kind}), do: to_string(kind)
  defp inspect_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp inspect_reason(reason) when is_binary(reason), do: reason
  defp inspect_reason(reason), do: inspect(reason)
end
