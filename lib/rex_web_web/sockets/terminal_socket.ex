defmodule RexWebWeb.Sockets.TerminalSocket do
  @moduledoc """
  Dedicated binary WebSocket handler (`WebSock`) for `rexweb.terminal.v1`.

  Lifecycle:
  1. Starts in `:awaiting_auth` with a strict pre-auth timer (default 5s).
     No terminal data is streamed before atomic grant redemption.
  2. First browser message MUST be JSON `{"type":"auth","grant":"<token>"}`.
  3. Redeems grant via `RexWeb.Auth.redeem_grant/3` (single-use, scoped to the
     authenticated session cookie).
  4. Starts a supervised `RexWeb.TerminalBridge` for the authorized target.
  5. Forwards binary frames (`0x01` snapshot, `0x02` live VT) and JSON control
     frames (`ready`, `snapshot_end`, `resize`, `theme`, `child_exited`, `gap`,
     `error`, `closed`, `input_result`) to the browser, and validates every
     inbound browser frame (`ack`, `input`, `paste`, `resize`, `ping`).
  6. Terminates immediately on `:session_revoked` (logout) or bridge crash.
  """

  @behaviour WebSock

  alias RexWeb.{Auth, Config, TerminalBridge, TerminalSupervisor}

  defstruct [
    :session_token,
    :pre_auth_timer,
    :bridge,
    :bridge_mon,
    :generation,
    phase: :awaiting_auth
  ]

  @max_json_bytes 6 * 256 * 1024 + 128

  def max_json_bytes, do: @max_json_bytes

  @impl true
  def init(%{session_token: session_token}) do
    timer = Process.send_after(self(), :pre_auth_timeout, Config.limit(:pre_auth_timeout_ms))
    {:ok, %__MODULE__{session_token: session_token, pre_auth_timer: timer}}
  end

  @impl true
  def handle_in({data, _opcode}, state) when byte_size(data) > @max_json_bytes do
    {:stop, :normal, {1009, "terminal_message_too_large"}, state}
  end

  def handle_in({data, _opcode}, %{phase: :awaiting_auth} = state) when byte_size(data) > 1024 do
    {:stop, :normal, {4002, "expected_auth_frame"}, state}
  end

  def handle_in({text, opcode: :text}, %{phase: :awaiting_auth} = state) do
    case Jason.decode(text) do
      {:ok, %{"type" => "auth", "grant" => grant_token}} when is_binary(grant_token) ->
        if state.pre_auth_timer, do: Process.cancel_timer(state.pre_auth_timer)

        case Auth.redeem_grant(state.session_token, grant_token, self()) do
          {:ok, grant} ->
            case TerminalSupervisor.start_bridge(
                   socket_pid: self(),
                   host_id: grant.host_id,
                   host_revision: grant.host_revision,
                   rex_session_id: grant.rex_session_id,
                   block_id: grant.block_id,
                   writable: grant.writable,
                   generation: grant.generation
                 ) do
              {:ok, bridge} ->
                mon = Process.monitor(bridge)

                {:ok,
                 %{
                   state
                   | phase: :attached,
                     pre_auth_timer: nil,
                     bridge: bridge,
                     bridge_mon: mon,
                     generation: grant.generation
                 }}

              {:error, _reason} ->
                {:stop, :normal, {1011, "bridge_start_failed"}, state}
            end

          {:error, :socket_limit_reached} ->
            {:stop, :normal, {1013, "socket_limit_reached"}, state}

          {:error, _reason} ->
            {:stop, :normal, {4001, "unauthorized_grant"}, %{state | pre_auth_timer: nil}}
        end

      _ ->
        {:stop, :normal, {4002, "expected_auth_frame"}, state}
    end
  end

  def handle_in({_data, opcode: :binary}, %{phase: :awaiting_auth} = state) do
    {:stop, :normal, {4002, "expected_auth_frame"}, state}
  end

  def handle_in({text, opcode: :text}, %{phase: :attached} = state) do
    case Jason.decode(text) do
      {:ok, %{"type" => "ack", "seq" => seq_val}} ->
        case parse_seq(seq_val) do
          {:ok, seq} ->
            TerminalBridge.browser_ack(state.bridge, seq)
            {:ok, state}

          :error ->
            {:push,
             json_frame(%{type: "error", code: "invalid_ack", message: "Invalid ack sequence"}),
             state}
        end

      {:ok, %{"type" => "input", "data" => data}} when is_binary(data) ->
        input_result(state, byte_size(data), fn ->
          TerminalBridge.send_input(state.bridge, data)
        end)

      {:ok, %{"type" => "paste", "text" => paste_text}} when is_binary(paste_text) ->
        input_result(state, nil, fn -> TerminalBridge.send_paste(state.bridge, paste_text) end)

      {:ok, %{"type" => "resize", "cols" => cols, "rows" => rows} = msg}
      when is_integer(cols) and is_integer(rows) ->
        opts = [
          cell_width_px: Map.get(msg, "cell_width_px"),
          cell_height_px: Map.get(msg, "cell_height_px")
        ]

        case with_writer(state, fn ->
               TerminalBridge.request_resize(state.bridge, cols, rows, opts)
             end) do
          :ok ->
            {:ok, state}

          {:ok, _} ->
            {:ok, state}

          {:error, reason} ->
            {:push,
             json_frame(%{type: "error", code: "resize_failed", message: format_error(reason)}),
             state}
        end

      {:ok, %{"type" => "ping"}} ->
        {:push, json_frame(%{type: "pong"}), state}

      _ ->
        {:push,
         json_frame(%{
           type: "error",
           code: "invalid_message",
           message: "Unsupported or malformed message"
         }), state}
    end
  end

  def handle_in({_data, opcode: :binary}, %{phase: :attached} = state) do
    {:push,
     json_frame(%{
       type: "error",
       code: "unexpected_binary",
       message: "Client must send JSON text frames"
     }), state}
  end

  @impl true
  def handle_info(:pre_auth_timeout, %{phase: :awaiting_auth} = state) do
    {:stop, :normal, {4003, "auth_timeout"}, state}
  end

  def handle_info(:pre_auth_timeout, state), do: {:ok, state}

  def handle_info(:session_revoked, state) do
    {:stop, :normal, {4004, "session_revoked"}, state}
  end

  def handle_info(:writer_lease_revoked, %{bridge: bridge} = state) when is_pid(bridge) do
    TerminalBridge.set_writable(bridge, false)
    {:ok, state}
  end

  def handle_info(:writer_lease_revoked, state), do: {:ok, state}

  def handle_info({:bridge_binary, frame}, state) when is_binary(frame) do
    {:push, {:binary, frame}, state}
  end

  def handle_info({:bridge_control, map}, state) when is_map(map) do
    {:push, json_frame(map), state}
  end

  def handle_info({:bridge_error, code, message}, state) do
    {:push, json_frame(%{type: "error", code: code, message: message}), state}
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{bridge_mon: mon} = state) do
    {:stop, :normal, {1000, "bridge_closed"}, state}
  end

  def handle_info(_other, state) do
    {:ok, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.pre_auth_timer, do: Process.cancel_timer(state.pre_auth_timer)
    :ok
  end

  defp json_frame(map) do
    {:text, Jason.encode!(map)}
  end

  @max_sequence 18_446_744_073_709_551_615

  defp parse_seq(seq) when is_binary(seq) and byte_size(seq) in 1..20 do
    case Integer.parse(seq) do
      {n, ""} when n > 0 and n <= @max_sequence ->
        if Integer.to_string(n) == seq, do: {:ok, n}, else: :error

      _ ->
        :error
    end
  end

  defp parse_seq(_), do: :error

  defp input_result(state, expected_bytes, operation) do
    result =
      case with_writer(state, operation) do
        :ok ->
          %{type: "input_result", ok: true}

        {:ok, accepted} when is_integer(expected_bytes) and accepted != expected_bytes ->
          %{type: "input_result", ok: false, error: "partial_write"}

        {:ok, _} ->
          %{type: "input_result", ok: true}

        {:error, reason} ->
          %{type: "input_result", ok: false, error: format_error(reason)}
      end

    {:push, json_frame(result), state}
  end

  defp with_writer(state, operation) do
    if Auth.writable_socket?(state.session_token, self()),
      do: operation.(),
      else: {:error, :read_only}
  catch
    :exit, _ -> {:error, :outcome_unknown}
  end

  defp format_error(%{outcome: :outcome_unknown}), do: "outcome_unknown"
  defp format_error(%{kind: kind}), do: to_string(kind)
  defp format_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)
end
