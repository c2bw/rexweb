defmodule RexWeb.WorkspaceController do
  @moduledoc """
  Per-LiveView control-plane GenServer owning a dedicated `RexEx` control
  client, session event subscription, watermark tracking, and authoritative
  workspace mutations.

  Design invariants:
  - Subscribes to `RexEx.Events.subscribe_session/3` atomically with the
    initial `session.view` snapshot and watermark (`event_seq`).
  - Treats the Rex server as the single source of truth; reconciles mutations
    and external events via authoritative snapshots, and resyncs on gaps.
  - Monitors the owning LiveView process and cleans up subscriptions and the
    dedicated `RexEx` client on exit without ever destroying borrowed sessions.
  """

  use GenServer

  alias RexWeb.Activity.Service, as: ActivityService
  alias RexWeb.{Config, HostRegistry, Layout, ProgramStatus}

  defstruct [
    :backend,
    :activity_service,
    :owner_pid,
    :owner_mon,
    :host_id,
    :host_revision,
    :client,
    :client_mon,
    :reconnect_timer,
    :server_version,
    :sessions,
    :selected_session_id,
    :selection_notice,
    :view,
    :event_ref,
    :event_seq,
    host_generation: 0,
    reconnect_attempt: 0,
    program_statuses: %{},
    connection_status: :connecting,
    connection_error: nil,
    stale?: false
  ]

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  def refresh(ctrl), do: safe_call(ctrl, :refresh, 10_000, :timeout)

  def refresh_program_statuses(ctrl, context, block_ids),
    do: GenServer.cast(ctrl, {:refresh_program_statuses, context, block_ids})

  def select_host(ctrl, host_id, selected_session_id \\ nil),
    do: safe_call(ctrl, {:select_host, host_id, selected_session_id}, 10_000, :timeout)

  def select_session(ctrl, session_id),
    do: safe_call(ctrl, {:select_session, session_id}, 10_000, :timeout)

  def create_session(ctrl, label \\ nil),
    do: safe_call(ctrl, {:create_session, label}, 10_000, :outcome_unknown)

  def rename_session(ctrl, session_id, label),
    do: safe_call(ctrl, {:rename_session, session_id, label}, 10_000, :outcome_unknown)

  def move_session(ctrl, generation, session_id, target_id, position),
    do:
      safe_call(
        ctrl,
        {:move_session, generation, session_id, target_id, position},
        10_000,
        :outcome_unknown
      )

  def destroy_session(ctrl, session_id),
    do: safe_call(ctrl, {:destroy_session, session_id}, 10_000, :outcome_unknown)

  def create_window(ctrl, label \\ nil),
    do: safe_call(ctrl, {:create_window, label}, 10_000, :outcome_unknown)

  def launch_script(ctrl, destination, opts),
    do: safe_call(ctrl, {:launch_script, destination, opts}, 30_000, :outcome_unknown)

  def focus_window(ctrl, window_id),
    do: safe_call(ctrl, {:focus_window, window_id}, 10_000, :timeout)

  def rename_window(ctrl, window_id, label),
    do: safe_call(ctrl, {:rename_window, window_id, label}, 10_000, :outcome_unknown)

  def close_window(ctrl, window_id),
    do: safe_call(ctrl, {:close_window, window_id}, 10_000, :outcome_unknown)

  def move_window(ctrl, window_id, before_window_id),
    do: safe_call(ctrl, {:move_window, window_id, before_window_id}, 10_000, :outcome_unknown)

  def transfer_window(ctrl, window_id, destination_session_id),
    do:
      safe_call(
        ctrl,
        {:transfer_window, window_id, destination_session_id},
        10_000,
        :outcome_unknown
      )

  def split_block(ctrl, block_id, direction),
    do: safe_call(ctrl, {:split_block, block_id, direction}, 10_000, :outcome_unknown)

  def focus_block(ctrl, block_id),
    do: safe_call(ctrl, {:focus_block, block_id}, 10_000, :timeout)

  def rename_block(ctrl, block_id, label),
    do: safe_call(ctrl, {:rename_block, block_id, label}, 10_000, :outcome_unknown)

  def swap_blocks(ctrl, first_block_id, other_block_id),
    do: safe_call(ctrl, {:swap_blocks, first_block_id, other_block_id}, 10_000, :outcome_unknown)

  def move_block(ctrl, block_id, anchor_block_id, opts \\ []),
    do: safe_call(ctrl, {:move_block, block_id, anchor_block_id, opts}, 10_000, :outcome_unknown)

  def move_block_to_new_window(ctrl, block_id),
    do: safe_call(ctrl, {:move_block_to_new_window, block_id}, 10_000, :outcome_unknown)

  def move_block_to_window(ctrl, block_id, window_id),
    do: safe_call(ctrl, {:move_block_to_window, block_id, window_id}, 10_000, :outcome_unknown)

  def float_block(ctrl, block_id, bounds \\ {0.15, 0.12, 0.65, 0.65}),
    do: safe_call(ctrl, {:float_block, block_id, bounds}, 10_000, :outcome_unknown)

  def move_layer(ctrl, layer_id, x, y),
    do: safe_call(ctrl, {:move_layer, layer_id, x, y}, 10_000, :outcome_unknown)

  def dock_block(ctrl, block_id),
    do: safe_call(ctrl, {:dock_block, block_id}, 10_000, :outcome_unknown)

  def set_layer_state(ctrl, layer_id, mode),
    do: safe_call(ctrl, {:set_layer_state, layer_id, mode}, 10_000, :outcome_unknown)

  def raise_layer(ctrl, layer_id),
    do: safe_call(ctrl, {:raise_layer, layer_id}, 10_000, :outcome_unknown)

  def lower_layer(ctrl, layer_id),
    do: safe_call(ctrl, {:lower_layer, layer_id}, 10_000, :outcome_unknown)

  def close_layer(ctrl, layer_id),
    do: safe_call(ctrl, {:close_layer, layer_id}, 10_000, :outcome_unknown)

  def zoom_block(ctrl, block_id, zoom \\ :toggle),
    do: safe_call(ctrl, {:zoom_block, block_id, zoom}, 10_000, :outcome_unknown)

  def close_block(ctrl, block_id),
    do: safe_call(ctrl, {:close_block, block_id}, 10_000, :outcome_unknown)

  def resize_split(ctrl, first_block_id, second_block_id, direction, ratio) do
    safe_call(
      ctrl,
      {:resize_split, first_block_id, second_block_id, direction, ratio},
      10_000,
      :outcome_unknown
    )
  end

  def undo_close(ctrl), do: safe_call(ctrl, :undo_close, 10_000, :outcome_unknown)

  def terminal_ports(ctrl, block_id) when is_binary(block_id),
    do: safe_call(ctrl, {:terminal_ports, block_id}, 5_000, :timeout)

  def reply_client_event(ctrl, call_id, opts, fence \\ [])
      when is_binary(call_id) and is_list(opts) and is_list(fence),
      do: safe_call(ctrl, {:reply_client_event, call_id, opts, fence}, 5_000, :timeout)

  defp safe_call(ctrl, request, timeout, on_exit_error) do
    GenServer.call(ctrl, request, timeout)
  catch
    :exit, _ -> {:error, on_exit_error}
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    owner_pid = Keyword.fetch!(opts, :owner_pid)
    owner_mon = Process.monitor(owner_pid)
    :ok = HostRegistry.subscribe()

    default_activity_service =
      if Application.get_env(:rex_web, :activity_poll_enabled, false),
        do: ActivityService,
        else: nil

    state = %__MODULE__{
      backend: Keyword.get(opts, :backend, Config.rex_backend()),
      activity_service: Keyword.get(opts, :activity_service, default_activity_service),
      owner_pid: owner_pid,
      owner_mon: owner_mon,
      host_id: Keyword.get(opts, :host_id, "local"),
      selected_session_id: Keyword.get(opts, :selected_session_id),
      sessions: []
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    state = connect_and_retry(state)
    notify_owner(state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:refresh, _from, state) do
    state =
      case ensure_client(state) do
        {:ok, _client} ->
          state |> refresh_sessions() |> maybe_refresh_selected_view()

        {:error, _} ->
          state |> disconnect_client() |> Map.put(:reconnect_attempt, 0) |> connect_and_retry()
      end

    notify_owner(state)
    {:reply, :ok, state}
  end

  def handle_call({:select_host, host_id, selected_session_id}, _from, state)
      when is_binary(host_id) or is_nil(host_id) do
    next_gen = state.host_generation + 1

    state =
      state
      |> disconnect_client()
      |> Map.merge(%{
        host_id: host_id,
        host_revision: nil,
        host_generation: next_gen,
        selected_session_id: selected_session_id,
        selection_notice: nil,
        sessions: [],
        view: nil,
        program_statuses: %{},
        reconnect_attempt: 0,
        connection_status: :connecting,
        connection_error: nil,
        stale?: false
      })
      |> connect_and_retry()

    notify_owner(state)
    {:reply, {:ok, next_gen}, state}
  end

  def handle_call({:select_session, session_id}, _from, state) when is_binary(session_id) do
    if match?({:ok, _}, ensure_client(state)) and
         Enum.any?(state.sessions, &(&1.id == session_id)) do
      state = subscribe_and_load_session(%{state | selection_notice: nil}, session_id)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:reply, {:error, "session_unavailable"}, state}
    end
  end

  def handle_call({:create_session, label}, _from, state) do
    with {:ok, client} <- ensure_client(state),
         {:ok, created} <- state.backend.create_session(client, label: label) do
      new_id = Map.fetch!(created, "session_id")

      state =
        state
        |> refresh_sessions()
        |> subscribe_and_load_session(new_id)

      notify_owner(state)
      {:reply, {:ok, new_id}, state}
    else
      {:error, reason} ->
        {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:launch_script, destination, opts}, _from, state) do
    with {:ok, client} <- ensure_client(state),
         {:ok, sid} <- launch_script_terminal(state, client, destination, opts) do
      state =
        state
        |> Map.put(:selection_notice, nil)
        |> refresh_sessions()
        |> subscribe_and_load_session(sid)

      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, %{outcome: :outcome_unknown}} ->
        {:reply, {:error, :outcome_unknown}, state}

      {:error, %{kind: :invalid_response}} ->
        {:reply, {:error, :outcome_unknown}, state}

      {:error, reason} when reason in [:not_connected, :session_unavailable, :outcome_unknown] ->
        {:reply, {:error, reason}, state}

      {:error, _reason} ->
        {:reply, {:error, :launch_failed}, state}
    end
  end

  def handle_call({:rename_session, session_id, label}, _from, state) do
    with {:ok, client} <- ensure_client(state),
         :ok <- state.backend.rename_session(client, session_id, label) do
      state =
        state
        |> refresh_sessions()
        |> maybe_refresh_selected_view()

      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call(
        {:move_session, generation, session_id, target_id, position},
        _from,
        %{host_generation: generation} = state
      ) do
    with {:ok, client} <- ensure_client(state),
         {:ok, before_id} <- session_move_anchor(state.sessions, session_id, target_id, position),
         :ok <- state.backend.move_session(client, session_id, before_id) do
      state = refresh_sessions(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} ->
        case format_reason(reason) do
          :outcome_unknown ->
            state = refresh_sessions(state)
            notify_owner(state)
            {:reply, {:error, :outcome_unknown}, state}

          error ->
            {:reply, {:error, error}, state}
        end
    end
  end

  def handle_call({:move_session, _, _, _, _}, _from, state),
    do: {:reply, {:error, "stale_host"}, state}

  def handle_call({:destroy_session, session_id}, _from, state) do
    with {:ok, client} <- ensure_client(state),
         :ok <- state.backend.destroy_session(client, session_id) do
      sync_activity_session(
        state.activity_service,
        state.host_id,
        state.host_revision,
        session_id,
        %{}
      )

      state =
        if state.selected_session_id == session_id do
          state
          |> unsubscribe_current()
          |> Map.merge(%{
            selected_session_id: nil,
            view: nil,
            selection_notice: nil
          })
        else
          state
        end
        |> refresh_sessions()
        |> auto_select_first_session()

      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:create_window, label}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) do
    with {:ok, client} <- ensure_client(state),
         {:ok, _win} <- state.backend.create_window(client, sid, label: label, focus: true) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:focus_window, window_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(window_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, _} <- state.backend.focus_window(client, sid, window_id) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:rename_window, window_id, label}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(window_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, _} <- state.backend.rename_window(client, sid, window_id, label) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:close_window, window_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(window_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, _} <- state.backend.close_window(client, sid, window_id) do
      state =
        state
        |> refresh_sessions()
        |> maybe_refresh_selected_view()

      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:split_block, block_id, direction}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and direction in [:horizontal, :vertical] do
    with {:ok, client} <- ensure_client(state),
         {:ok, target} <- state.backend.bind_target(client, sid, block_id),
         {:ok, _res} <- split_block_preserving_cwd(state.backend, client, target, direction) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:focus_block, block_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(block_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, target} <- state.backend.bind_target(client, sid, block_id),
         {:ok, _} <- state.backend.focus_block(client, target) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:close_block, block_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(block_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, target} <- state.backend.bind_target(client, sid, block_id),
         {:ok, _} <- state.backend.close_block(client, target) do
      state =
        state
        |> refresh_sessions()
        |> maybe_refresh_selected_view()

      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call(
        {:resize_split, first_id, second_id, direction, ratio},
        _from,
        %{selected_session_id: sid} = state
      )
      when is_binary(sid) and direction in [:horizontal, :vertical] and is_float(ratio) do
    clamped = ratio |> max(0.1) |> min(0.9)

    with {:ok, client} <- ensure_client(state),
         {:ok, first} <- state.backend.bind_target(client, sid, first_id),
         {:ok, second} <- state.backend.bind_target(client, sid, second_id),
         {:ok, _} <- state.backend.resize_split(client, first, second, direction, clamped) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:zoom_block, block_id, zoom}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(block_id) and (is_boolean(zoom) or zoom == :toggle) do
    zoom = resolve_zoom(state.view, block_id, zoom)

    with {:ok, client} <- ensure_client(state),
         {:ok, target} <- state.backend.bind_target(client, sid, block_id),
         {:ok, _} <- state.backend.zoom_block(client, target, zoom) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call(
        {:move_window, window_id, before_id},
        _from,
        %{selected_session_id: sid} = state
      )
      when is_binary(sid) and is_binary(window_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, _} <- state.backend.move_window(client, sid, window_id, before_id) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call(
        {:transfer_window, window_id, dest_sid},
        _from,
        %{selected_session_id: sid} = state
      )
      when is_binary(sid) and is_binary(window_id) and is_binary(dest_sid) and sid != dest_sid do
    with {:ok, client} <- ensure_client(state),
         {:ok, _} <- state.backend.transfer_window(client, sid, window_id, dest_sid, focus: true) do
      state =
        state
        |> refresh_sessions()
        |> subscribe_and_load_session(dest_sid)

      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:rename_block, block_id, label}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(block_id) and is_binary(label) do
    with {:ok, client} <- ensure_client(state),
         {:ok, target} <- state.backend.bind_target(client, sid, block_id),
         {:ok, _} <- state.backend.rename_block(client, target, label) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:swap_blocks, first_id, other_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(first_id) and is_binary(other_id) and first_id != other_id do
    with {:ok, client} <- ensure_client(state),
         {:ok, first} <- state.backend.bind_target(client, sid, first_id),
         {:ok, other} <- state.backend.bind_target(client, sid, other_id),
         {:ok, _} <- state.backend.swap_blocks(client, first, other) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call(
        {:move_block, block_id, anchor_id, opts},
        _from,
        %{selected_session_id: sid} = state
      )
      when is_binary(sid) and is_binary(block_id) and is_binary(anchor_id) and
             block_id != anchor_id do
    with {:ok, client} <- ensure_client(state),
         {:ok, target} <- state.backend.bind_target(client, sid, block_id),
         {:ok, anchor} <- state.backend.bind_target(client, sid, anchor_id),
         {:ok, _} <- state.backend.move_block(client, target, anchor, opts) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call(
        {:move_block_to_new_window, block_id},
        _from,
        %{selected_session_id: sid} = state
      )
      when is_binary(sid) and is_binary(block_id) do
    with {:ok, client} <- ensure_client(state),
         %{id: source_wid} = source_win <- find_block_window(state.view, block_id) do
      sole_tiled? =
        Layout.leaf_ids(source_win.tree) == [block_id] and source_win.floating_layers == []

      if sole_tiled? do
        # Moving a tab's sole pane to a new tab is equivalent to moving that tab to the end.
        result =
          if List.last(state.view.windows).id == source_wid do
            :ok
          else
            with {:ok, _} <- state.backend.move_window(client, sid, source_wid, nil),
                 {:ok, _} <- state.backend.focus_window(client, sid, source_wid),
                 do: :ok
          end

        case result do
          :ok ->
            state = maybe_refresh_selected_view(state)
            notify_owner(state)
            {:reply, :ok, state}

          {:error, reason} ->
            {:reply, {:error, format_reason(reason)}, state}
        end
      else
        case promote_block_to_new_window(state.backend, client, sid, block_id) do
          :ok ->
            state = maybe_refresh_selected_view(state)
            notify_owner(state)
            {:reply, :ok, state}

          {:error, reason} ->
            state = maybe_refresh_selected_view(state)
            notify_owner(state)
            {:reply, {:error, format_reason(reason)}, state}
        end
      end
    else
      nil -> {:reply, {:error, "Pane is no longer in this session"}, state}
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call(
        {:move_block_to_window, block_id, dest_window_id},
        _from,
        %{selected_session_id: sid} = state
      )
      when is_binary(sid) and is_binary(block_id) and is_binary(dest_window_id) do
    with {:ok, client} <- ensure_client(state),
         %{id: source_wid} <- find_block_window(state.view, block_id),
         true <- source_wid != dest_window_id,
         %{tree: dest_tree} = dest_win <-
           Enum.find(state.view.windows, &(&1.id == dest_window_id)),
         anchor_id when is_binary(anchor_id) <-
           dest_win.focused_block_id || Layout.first_leaf_id(dest_tree),
         true <- anchor_id != block_id,
         {:ok, target} <- state.backend.bind_target(client, sid, block_id),
         {:ok, anchor} <- state.backend.bind_target(client, sid, anchor_id),
         {:ok, _} <-
           state.backend.move_block(client, target, anchor,
             direction: :horizontal,
             side: :after,
             ratio: 0.5
           ) do
      _ = state.backend.focus_window(client, sid, dest_window_id)
      _ = state.backend.focus_block(client, target)
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      false -> {:reply, :ok, state}
      nil -> {:reply, {:error, "Destination tab is unavailable"}, state}
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:float_block, block_id, bounds}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(block_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, target} <- state.backend.bind_target(client, sid, block_id),
         {:ok, _} <- state.backend.float_block(client, target, bounds) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:move_layer, layer_id, x, y}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(layer_id) and is_number(x) and is_number(y) do
    with {:ok, client} <- ensure_client(state),
         %{floating_layers: layers} <- Layout.active_window(state.view),
         %{bounds: {_, _, width, height}} <-
           Enum.find(layers, &(&1.id == layer_id and &1.state != "minimized")),
         x = (x * 1.0) |> max(0.0) |> min(max(0.0, 1.0 - width)),
         y = (y * 1.0) |> max(0.0) |> min(max(0.0, 1.0 - height)),
         {:ok, _} <- state.backend.resize_layer(client, sid, layer_id, {x, y, width, height}) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      nil -> {:reply, {:error, "Floating layer is no longer visible"}, state}
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:dock_block, block_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(block_id) do
    window = Layout.active_window(state.view)

    with {:ok, client} <- ensure_client(state),
         %{floating_layers: layers} <- window,
         true <- Enum.any?(layers, &Map.has_key?(&1.blocks, block_id)),
         {:ok, target} <- state.backend.bind_target(client, sid, block_id) do
      result =
        case dock_anchor(state.backend, client, sid, window.tree) do
          {:ok, anchor, created_window_id} ->
            case state.backend.move_block(client, target, anchor,
                   direction: :horizontal,
                   side: :after,
                   ratio: 0.5
                 ) do
              {:ok, _} ->
                :ok

              {:error, reason} ->
                if is_binary(created_window_id) do
                  _ = state.backend.close_window(client, sid, created_window_id)
                end

                {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end

      state = maybe_refresh_selected_view(state)
      notify_owner(state)

      case result do
        :ok -> {:reply, :ok, state}
        {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
      _ -> {:reply, {:error, "Pane is no longer floating in this tab"}, state}
    end
  end

  def handle_call({:set_layer_state, layer_id, mode}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(layer_id) and mode in [:normal, :minimized] do
    opts = if mode == :normal, do: [focus: true], else: []

    with {:ok, client} <- ensure_client(state),
         {:ok, _} <- state.backend.set_layer_state(client, sid, layer_id, mode, opts) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:raise_layer, layer_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(layer_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, _} <- state.backend.raise_layer(client, sid, layer_id, nil) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:lower_layer, layer_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(layer_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, _} <- state.backend.lower_layer(client, sid, layer_id, nil) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:close_layer, layer_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(layer_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, _} <- state.backend.close_layer(client, sid, layer_id) do
      state = maybe_refresh_selected_view(state)
      notify_owner(state)
      {:reply, :ok, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call(:undo_close, _from, state) do
    with {:ok, client} <- ensure_client(state),
         {:ok, reopened} <- state.backend.undo_close(client) do
      state = refresh_sessions(state)

      state =
        case Map.get(reopened, "session_id") do
          sid when is_binary(sid) and sid != "" ->
            subscribe_and_load_session(state, sid)

          _ ->
            maybe_refresh_selected_view(state)
        end

      notify_owner(state)

      if is_binary(state.connection_error) do
        {:reply, {:error, state.connection_error}, state}
      else
        {:reply, {:ok, reopened}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
    end
  end

  def handle_call({:terminal_ports, block_id}, _from, %{selected_session_id: sid} = state)
      when is_binary(sid) and is_binary(block_id) do
    with {:ok, client} <- ensure_client(state),
         {:ok, target} <- state.backend.bind_target(client, sid, block_id),
         {:ok, %{"ports" => ports} = raw} when is_list(ports) <-
           state.backend.terminal_ports(client, target) do
      procs =
        Map.get(raw, "processes", [])
        |> Enum.reduce(%{}, fn p, acc ->
          case p do
            %{"pid" => pid, "name" => name} -> Map.put(acc, pid, name)
            _ -> acc
          end
        end)

      normalized =
        ports
        |> Enum.flat_map(fn entry ->
          port = Map.get(entry, "port")
          addr = Map.get(entry, "address") || Map.get(entry, "host") || "127.0.0.1"
          pid = Map.get(entry, "pid")

          if is_integer(port) and port in 1..65_535 do
            [%{port: port, address: addr, process: Map.get(procs, pid)}]
          else
            []
          end
        end)
        |> Enum.uniq_by(& &1.port)
        |> Enum.sort_by(& &1.port)

      {:reply, {:ok, normalized}, state}
    else
      {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
      _ -> {:reply, {:ok, []}, state}
    end
  end

  def handle_call({:reply_client_event, call_id, opts, fence}, _from, state) do
    expected_host = Keyword.get(fence, :host_id, state.host_id)
    expected_gen = Keyword.get(fence, :host_generation, state.host_generation)
    expected_client = Keyword.get(fence, :client, state.client)

    cond do
      state.host_id != expected_host or state.host_generation != expected_gen or
          state.client != expected_client ->
        {:reply, {:error, "stale_host_context"}, state}

      true ->
        with {:ok, client} <- ensure_client(state),
             :ok <- state.backend.reply_client_event(client, call_id, opts) do
          {:reply, :ok, state}
        else
          {:error, reason} -> {:reply, {:error, format_reason(reason)}, state}
        end
    end
  end

  def handle_call(_other, _from, state) do
    {:reply, {:error, "no_active_session"}, state}
  end

  @impl true
  def handle_cast(
        {:refresh_program_statuses, {host, generation, session_id}, block_ids},
        %{host_id: host, host_generation: generation, selected_session_id: session_id} = state
      )
      when is_binary(session_id) do
    case ensure_client(state) do
      {:ok, client} ->
        statuses =
          Enum.reduce(block_ids, state.program_statuses, fn block_id, acc ->
            with true <- Layout.has_terminal?(state.view, block_id),
                 {:ok, records} <-
                   read_program_status(state.backend, client, session_id, block_id) do
              Map.put(acc, block_id, records)
            else
              _ -> acc
            end
          end)

        updated = %{state | program_statuses: statuses}

        if statuses != state.program_statuses do
          sync_activity_session(updated)
          notify_owner(updated)
        end

        {:noreply, updated}

      {:error, _} ->
        {:noreply, state}
    end
  end

  def handle_cast({:refresh_program_statuses, _context, _block_ids}, state), do: {:noreply, state}

  # --- Upstream Rex Events ---

  @impl true
  def handle_info({:rex_ex, ref, {:event, event}}, %{event_ref: ref} = state)
      when is_reference(ref) do
    if state.client, do: _ = state.backend.ack_event(state.client, ref, 1)

    seq = Map.get(event, :seq) || Map.get(event, "seq")

    if is_integer(seq) and is_integer(state.event_seq) and seq <= state.event_seq do
      {:noreply, state}
    else
      base_state = %{state | event_seq: seq || state.event_seq, stale?: false}

      case apply_program_status_event(base_state, event) do
        {:program_status, next_state} ->
          if next_state.program_statuses != state.program_statuses do
            sync_activity_session(next_state)
            notify_owner(next_state)
          end

          {:noreply, next_state}

        {:other, next_state} ->
          next_state =
            next_state
            |> refresh_sessions()
            |> maybe_refresh_selected_view()

          if next_state.stale? do
            recover_workspace(next_state)
          else
            notify_owner(next_state)
            maybe_forward_client_action(next_state, event)
            {:noreply, next_state}
          end
      end
    end
  end

  def handle_info({:rex_ex, ref, {tag, _}}, %{event_ref: ref} = state)
      when tag in [:gap, :error, :closed] and is_reference(ref),
      do: recover_workspace(state)

  def handle_info({:rex_ex, ref, :closed}, %{event_ref: ref} = state)
      when is_reference(ref),
      do: recover_workspace(state)

  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{client_mon: mon} = state),
    do: recover_workspace(state)

  def handle_info({:timeout, timer, :reconnect}, %{reconnect_timer: timer} = state) do
    state = connect_and_retry(%{state | reconnect_timer: nil})
    notify_owner(state)
    {:noreply, state}
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, %{owner_mon: mon} = state) do
    {:stop, :normal, state}
  end

  def handle_info(
        {:host_profile_changed, id, revision},
        %{host_id: id, host_revision: current_rev} = state
      )
      when current_rev == revision or is_nil(current_rev) do
    state =
      state
      |> disconnect_client()
      |> Map.merge(%{
        host_revision: nil,
        host_generation: state.host_generation + 1,
        reconnect_attempt: 0,
        selected_session_id: nil,
        view: nil,
        sessions: [],
        program_statuses: %{}
      })
      |> connect_and_retry()

    notify_owner(state)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = disconnect_client(state)
    :ok
  end

  # --- Internal Helpers ---

  defp recover_workspace(state) do
    state =
      state
      |> disconnect_client()
      |> Map.merge(%{
        connection_status: :disconnected,
        connection_error: "Reconnecting to Rex",
        stale?: true
      })
      |> schedule_reconnect()

    notify_owner(state)
    {:noreply, state}
  end

  defp connect_and_retry(%{client: client} = state) when is_pid(client), do: discover(state)

  defp connect_and_retry(%{host_id: nil} = state) do
    %{state | connection_status: :disconnected, connection_error: nil, stale?: false}
  end

  defp connect_and_retry(state) do
    with {:ok, client_opts, revision} <- HostRegistry.connection_opts(state.host_id),
         {:ok, client} <- state.backend.start_client(client_opts) do
      state = %{
        state
        | client: client,
          client_mon: Process.monitor(client),
          host_revision: revision
      }

      discover(state)
    else
      {:error, reason} ->
        connection_failed(state, reason)
    end
  end

  defp discover(%{client: client, backend: backend} = state) do
    with :ok <- backend.await_ready(client, timeout: 5_000),
         {:ok, version} <- backend.server_version(client) do
      state =
        %{
          state
          | server_version: version,
            connection_status: :connected,
            connection_error: nil,
            stale?: false
        }
        |> refresh_sessions()

      if state.connection_error do
        connection_failed(state, :session_list_unavailable)
      else
        select_after_reconnect(state)
      end
    else
      {:error, reason} -> connection_failed(state, reason)
    end
  end

  defp select_after_reconnect(
         %{selected_session_id: id, sessions: [], reconnect_attempt: attempt} = state
       )
       when is_binary(id) and attempt < 6 do
    # A restarted server may accept connections before the first workspace exists.
    state
    |> Map.merge(%{
      view: nil,
      program_statuses: %{},
      selection_notice: "Previously selected Rex session is unavailable"
    })
    |> schedule_reconnect()
  end

  defp select_after_reconnect(state) do
    previous_id = state.selected_session_id
    previous_exists? = Enum.any?(state.sessions, &(&1.id == previous_id))

    state =
      if previous_exists? do
        subscribe_and_load_session(%{state | selection_notice: nil}, previous_id)
      else
        %{state | selected_session_id: nil, view: nil, program_statuses: %{}}
        |> auto_select_first_session()
      end

    cond do
      state.connection_error ->
        connection_failed(%{state | selected_session_id: previous_id}, :session_view_unavailable)

      previous_id && not previous_exists? ->
        %{
          state
          | reconnect_attempt: 0,
            selection_notice: "Previously selected Rex session is unavailable"
        }

      true ->
        %{state | reconnect_attempt: 0}
    end
  end

  defp connection_failed(state, reason) do
    state
    |> disconnect_client()
    |> Map.merge(%{
      connection_status: :disconnected,
      connection_error: "Rex unavailable: #{format_reason(reason)}",
      stale?: true
    })
    |> schedule_reconnect()
  end

  defp schedule_reconnect(%{reconnect_attempt: attempt} = state) when attempt < 6 do
    delay = min(5_000, 250 * Integer.pow(2, attempt))
    timer = :erlang.start_timer(delay + :rand.uniform(150), self(), :reconnect)
    %{state | reconnect_timer: timer, reconnect_attempt: attempt + 1}
  end

  defp schedule_reconnect(state), do: state

  defp disconnect_client(state) do
    if state.reconnect_timer, do: Process.cancel_timer(state.reconnect_timer)
    state = unsubscribe_current(state)
    if state.client_mon, do: Process.demonitor(state.client_mon, [:flush])
    if is_pid(state.client), do: state.backend.stop_client(state.client)
    %{state | client: nil, client_mon: nil, reconnect_timer: nil}
  end

  defp refresh_sessions(%{client: client} = state) when is_pid(client) do
    case state.backend.list_sessions(client) do
      {:ok, raw_sessions} ->
        sessions =
          Enum.map(raw_sessions, fn s ->
            sid = Map.get(s, "session_id") || Map.get(s, :id)
            label = Map.get(s, "label")
            %{id: sid, label: if(is_binary(label) and label != "", do: label, else: sid)}
          end)

        %{state | sessions: sessions, connection_error: nil}

      {:error, reason} ->
        %{state | connection_error: "Failed to list sessions: #{format_reason(reason)}"}
    end
  end

  defp refresh_sessions(state), do: state

  defp session_move_anchor(sessions, session_id, target_id, position)
       when session_id != target_id and position in ["before", "after"] do
    ids = Enum.map(sessions, & &1.id)
    remaining = List.delete(ids, session_id)

    case {session_id in ids, Enum.split_while(remaining, &(&1 != target_id))} do
      {true, {_, [^target_id | rest]}} ->
        {:ok, if(position == "before", do: target_id, else: List.first(rest))}

      _ ->
        {:error, :session_unavailable}
    end
  end

  defp session_move_anchor(_, _, _, _), do: {:error, :invalid_session_move}

  defp auto_select_first_session(%{selected_session_id: nil, sessions: [first | _]} = state) do
    subscribe_and_load_session(state, first.id)
  end

  defp auto_select_first_session(state), do: state

  defp subscribe_and_load_session(%{client: client} = state, session_id) when is_pid(client) do
    if state.reconnect_timer, do: Process.cancel_timer(state.reconnect_timer)
    state = unsubscribe_current(%{state | reconnect_timer: nil, reconnect_attempt: 0})

    case state.backend.subscribe_session(client, session_id, []) do
      {:ok, ref, %{view: raw_view} = meta} ->
        view = Layout.project_view(raw_view)

        next_state = %{
          state
          | selected_session_id: session_id,
            event_ref: ref,
            event_seq: Map.get(meta, :event_seq, 0),
            view: view,
            program_statuses: fetch_program_statuses(state.backend, client, session_id, view),
            stale?: false,
            connection_error: nil
        }

        sync_activity_session(next_state)
        next_state

      {:error, reason} ->
        %{
          state
          | selected_session_id: nil,
            view: nil,
            program_statuses: %{},
            connection_error: "Failed to open session: #{format_reason(reason)}"
        }
    end
  end

  defp subscribe_and_load_session(state, _session_id), do: state

  defp maybe_refresh_selected_view(%{client: client, selected_session_id: sid} = state)
       when is_pid(client) and is_binary(sid) do
    case state.backend.session_view(client, sid) do
      {:ok, raw_view} ->
        case Layout.project_view(raw_view) do
          %{revision: rev} = view ->
            if state.view && state.view.revision > rev do
              state
            else
              next_state = %{
                state
                | view: view,
                  program_statuses: refresh_program_statuses(state, view),
                  stale?: false
              }

              if next_state.program_statuses != state.program_statuses do
                sync_activity_session(next_state)
              end

              next_state
            end

          nil ->
            %{state | stale?: true}
        end

      {:error, %{kind: :session_not_found}} ->
        state
        |> unsubscribe_current()
        |> Map.merge(%{
          selected_session_id: nil,
          view: nil,
          program_statuses: %{},
          selection_notice: "Previously selected Rex session is unavailable"
        })
        |> auto_select_first_session()

      {:error, _reason} ->
        %{state | stale?: true}
    end
  end

  defp maybe_refresh_selected_view(state), do: state

  defp unsubscribe_current(%{client: client, event_ref: ref} = state)
       when is_pid(client) and is_reference(ref) do
    try do
      state.backend.unsubscribe_events(client, ref)
    catch
      _, _ -> :ok
    end

    %{state | event_ref: nil}
  end

  defp unsubscribe_current(state), do: %{state | event_ref: nil}

  defp ensure_client(%{client: client, connection_status: :connected, stale?: false} = state)
       when is_pid(client) do
    if Process.alive?(client) and HostRegistry.current?(state.host_id, state.host_revision),
      do: {:ok, client},
      else: {:error, :not_connected}
  end

  defp ensure_client(_), do: {:error, :not_connected}

  defp launch_script_terminal(state, client, :new, opts) do
    with {:ok, %{"session_id" => sid}} <- state.backend.create_session(client, opts),
         do: {:ok, sid}
  end

  defp launch_script_terminal(state, client, sid, opts) when is_binary(sid) do
    if Enum.any?(state.sessions, &(&1.id == sid)) do
      {label, opts} = Keyword.pop!(opts, :label)
      opts = Keyword.put_new_lazy(opts, :cwd, fn -> session_cwd(state, client, sid) end)

      with {:ok, _window} <-
             state.backend.create_window(client, sid, [window_label: label, focus: true] ++ opts),
           do: {:ok, sid}
    else
      {:error, :session_unavailable}
    end
  end

  defp session_cwd(state, client, sid) do
    with {:ok, raw_view} <- state.backend.session_view(client, sid),
         %{focused_block_id: bid} when is_binary(bid) <-
           raw_view |> Layout.project_view() |> Layout.active_window(),
         {:ok, target} <- state.backend.bind_target(client, sid, bid),
         {:ok, cwd} <- state.backend.terminal_cwd(client, target),
         do: cwd,
         else: (_ -> nil)
  end

  defp notify_owner(state) do
    send(
      state.owner_pid,
      {:workspace_state,
       %{
         host_id: state.host_id,
         host_generation: state.host_generation,
         host_revision: state.host_revision,
         connection_status: state.connection_status,
         connection_error: state.connection_error,
         server_version: state.server_version,
         sessions: state.sessions,
         selected_session_id: state.selected_session_id,
         selection_notice: state.selection_notice,
         view: state.view,
         program_statuses: summarize_program_statuses(state.program_statuses),
         stale?: state.stale?
       }}
    )
  end

  defp fetch_program_statuses(backend, client, session_id, view, cached \\ %{})

  defp fetch_program_statuses(backend, client, session_id, %{windows: windows}, cached) do
    windows
    |> Enum.flat_map(& &1.terminal_ids)
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn block_id, acc ->
      case Map.fetch(cached, block_id) do
        {:ok, records} ->
          Map.put(acc, block_id, records)

        :error ->
          case read_program_status(backend, client, session_id, block_id) do
            {:ok, records} -> Map.put(acc, block_id, records)
            {:error, _} -> Map.put(acc, block_id, %{})
          end
      end
    end)
  end

  defp fetch_program_statuses(_, _, _, _, _), do: %{}

  defp read_program_status(backend, client, session_id, block_id) do
    with {:ok, target} <- backend.bind_target(client, session_id, block_id),
         {:ok, records} when is_map(records) <- backend.program_status(client, target) do
      {:ok, records}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_program_status}
    end
  end

  defp refresh_program_statuses(state, view) do
    fetch_program_statuses(
      state.backend,
      state.client,
      state.selected_session_id,
      view,
      state.program_statuses
    )
  end

  # Direct RexEx subscriptions deliver wire envelopes.
  defp apply_program_status_event(state, %{"type" => "event"} = envelope) do
    case RexEx.Event.from_envelope(envelope) do
      {:ok, event} -> apply_program_status_event(state, event)
      {:error, _} -> {:other, state}
    end
  end

  defp apply_program_status_event(
         %{selected_session_id: session_id} = state,
         %RexEx.Event{session_id: session_id, block_id: block_id, block_event: event_name} = event
       )
       when is_binary(block_id) and
              event_name in ["program_status_changed", "program_status_removed"] do
    records = Map.get(state.program_statuses, block_id, %{})

    case RexEx.ProgramStatus.apply_event(records, event) do
      {:ok, updated} ->
        id = event.payload["id"]

        if ProgramStatus.older?(updated[id], records[id]) do
          {:program_status, state}
        else
          {:program_status, put_in(state.program_statuses[block_id], updated)}
        end

      {:error, _} ->
        {:program_status, state}
    end
  end

  defp apply_program_status_event(state, _event), do: {:other, state}

  defp summarize_program_statuses(statuses) do
    for {block_id, records} <- statuses,
        status = ProgramStatus.summarize(records),
        into: %{},
        do: {block_id, status}
  end

  defp sync_activity_session(%__MODULE__{
         activity_service: svc,
         host_id: host_id,
         host_revision: rev,
         selected_session_id: sid,
         program_statuses: statuses,
         stale?: false
       }) do
    sync_activity_session(svc, host_id, rev, sid, statuses)
  end

  defp sync_activity_session(_), do: :ok

  defp sync_activity_session(svc, host_id, rev, sid, statuses)
       when not is_nil(svc) and is_binary(host_id) and is_integer(rev) and is_binary(sid) and
              is_map(statuses) do
    ActivityService.sync_session_statuses(host_id, rev, sid, statuses, server: svc)
  end

  defp sync_activity_session(_, _, _, _, _), do: :ok

  defp resolve_zoom(%{windows: windows}, block_id, :toggle) do
    not Enum.any?(windows, &(&1.tiled_zoomed_block_id == block_id))
  end

  defp resolve_zoom(nil, _block_id, :toggle), do: true
  defp resolve_zoom(_view, _block_id, zoom), do: zoom

  defp split_block_preserving_cwd(backend, client, target, direction) do
    cwd =
      case backend.terminal_cwd(client, target) do
        {:ok, path} when is_binary(path) and byte_size(path) > 0 -> path
        _ -> nil
      end

    if cwd do
      case backend.split_block(client, target, direction, focus: true, cwd: cwd) do
        {:ok, _res} = ok ->
          ok

        {:error, _reason} ->
          backend.split_block(client, target, direction, focus: true)
      end
    else
      backend.split_block(client, target, direction, focus: true)
    end
  end

  defp dock_anchor(backend, client, sid, nil) do
    # Rex moves a block beside an existing anchor. An empty tiled layer has none.
    case backend.create_window(client, sid, focus: true) do
      {:ok, %{blocks: [anchor | _]} = win} ->
        wid = Map.get(win, :id) || Map.get(win, "window_id")
        {:ok, anchor, wid}

      {:ok, _} ->
        {:error, "The new tab did not provide a tiled pane"}

      {:error, _} = error ->
        error
    end
  end

  defp dock_anchor(backend, client, sid, tree) do
    with {:ok, anchor} <- backend.bind_target(client, sid, Layout.first_leaf_id(tree)) do
      {:ok, anchor, nil}
    end
  end

  defp find_block_window(%{windows: windows}, block_id) do
    Enum.find(windows, fn win ->
      Layout.contains_block?(win.tree, block_id) or Layout.floating_block?(win, block_id)
    end)
  end

  defp find_block_window(_, _), do: nil

  defp promote_block_to_new_window(backend, client, sid, block_id) do
    with {:ok, target} <- backend.bind_target(client, sid, block_id),
         {:ok, created} <- backend.create_window(client, sid, focus: true),
         {:ok, new_wid, anchor} <- resolve_created_window_anchor(backend, client, sid, created) do
      case backend.move_block(client, target, anchor,
             direction: :horizontal,
             side: :after,
             ratio: 0.5
           ) do
        {:ok, _} ->
          _ = close_ephemeral_block(backend, client, anchor)
          _ = backend.focus_block(client, target)
          :ok

        {:error, reason} ->
          _ = close_ephemeral_window(backend, client, sid, new_wid)
          {:error, reason}
      end
    end
  end

  defp resolve_created_window_anchor(_backend, _client, _sid, %{id: wid, blocks: [anchor | _]})
       when is_binary(wid) do
    {:ok, wid, anchor}
  end

  defp resolve_created_window_anchor(backend, client, sid, %{"window_id" => wid} = created)
       when is_binary(wid) do
    anchor_id =
      case Map.get(created, "block_ids") do
        [bid | _] when is_binary(bid) ->
          bid

        _ ->
          with {:ok, raw_view} <- backend.session_view(client, sid),
               %{windows: windows} <- Layout.project_view(raw_view),
               %{tree: tree} <- Enum.find(windows, &(&1.id == wid)) do
            Layout.first_leaf_id(tree)
          else
            _ -> nil
          end
      end

    case anchor_id do
      bid when is_binary(bid) ->
        with {:ok, anchor} <- backend.bind_target(client, sid, bid) do
          {:ok, wid, anchor}
        end

      _ ->
        _ = close_ephemeral_window(backend, client, sid, wid)
        {:error, "The new tab did not provide an anchor pane"}
    end
  end

  defp resolve_created_window_anchor(_backend, _client, _sid, _other),
    do: {:error, "The new tab did not provide an anchor pane"}

  defp close_ephemeral_block(backend, client, target) do
    if function_exported?(backend, :close_block, 3) do
      backend.close_block(client, target, undoable: false)
    else
      backend.close_block(client, target)
    end
  end

  defp close_ephemeral_window(backend, client, sid, wid) do
    if function_exported?(backend, :close_window, 4) do
      backend.close_window(client, sid, wid, undoable: false)
    else
      backend.close_window(client, sid, wid)
    end
  end

  defp format_reason(%{outcome: :outcome_unknown}), do: :outcome_unknown
  defp format_reason(:outcome_unknown), do: :outcome_unknown
  defp format_reason(%{kind: kind}), do: to_string(kind)
  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(_reason), do: "unexpected_error"

  defp maybe_forward_client_action(state, event) do
    kind = Map.get(event, :kind) || Map.get(event, :type) || Map.get(event, "type")
    data = Map.get(event, :data) || Map.get(event, "data") || %{}

    if kind in [:client_perform_requested, "client_perform_requested"] and is_map(data) do
      send(
        state.owner_pid,
        {:upstream_client_action,
         %{
           host_id: state.host_id,
           host_generation: state.host_generation,
           client: state.client,
           session_id: state.selected_session_id,
           data: data
         }}
      )
    end
  end
end
