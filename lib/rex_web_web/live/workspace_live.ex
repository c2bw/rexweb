defmodule RexWebWeb.WorkspaceLive do
  @moduledoc """
  Authenticated terminal-first Phoenix LiveView workspace (M1 + M2).

  Control plane only: delegates session discovery, event subscription, and
  authoritative layout mutations to a dedicated `RexWeb.WorkspaceController`.
  High-frequency terminal bytes travel exclusively over `/ws/terminal`
  (`rexweb.terminal.v1`) into isolated `phx-update="ignore"` pane containers.
  """

  use RexWebWeb, :live_view

  import RexWebWeb.WorkspaceComponents
  import RexWebWeb.CommandPalette
  import RexWebWeb.WorkspacePanels
  import RexWebWeb.Icons

  alias RexWeb.Actions.{Context, Dispatcher, Keymap, Registry, RexBridge}
  alias RexWeb.Activity.Reducer, as: ActivityReducer
  alias RexWeb.Activity.Service, as: ActivityService
  alias RexWeb.Forwards.Manager, as: ForwardManager
  alias RexWeb.SSH.Manager, as: SSHManager
  alias RexWeb.Transfers.Manager, as: TransferManager

  alias RexWeb.{
    Auth,
    CustomScripts,
    HostRegistry,
    Layout,
    Preferences,
    ProgramStatus,
    WorkspaceController
  }

  @impl true
  def mount(_params, _session, socket) do
    default_host = HostRegistry.default_host_id()

    socket =
      socket
      |> assign(:page_title, "RexWeb")
      |> assign(:controller, nil)
      |> assign(:connection_status, if(default_host, do: :connecting, else: :disconnected))
      |> assign(:connection_error, nil)
      |> assign(:server_version, nil)
      |> assign(:sessions, [])
      |> assign(:selected_session_id, nil)
      |> assign(:selection_notice, nil)
      |> assign(:view, nil)
      |> assign(:active_window, nil)
      |> assign(:program_statuses, %{})
      |> assign(:stale?, false)
      |> assign(:error_banner, nil)
      |> assign(:renaming_session_id, nil)
      |> assign(:renaming_window_id, nil)
      |> assign(:search_block_id, nil)
      |> assign(:search_query, "")
      |> assign(:palette_open, false)
      |> assign(:palette_query, "")
      |> assign(:palette_selected_id, nil)
      |> assign(:recent_actions, [])
      |> assign(:pending_confirm, nil)
      |> assign(:pending_input, nil)
      |> assign(:keymap_open, false)
      |> assign(:keymap_overrides, %{})
      |> assign(:keymap_error, nil)
      |> assign(:keymap_notice, nil)
      |> assign(:session_filter, "")
      |> assign(:mobile_nav_open, false)
      |> assign(:mobile_tiled_view, false)
      |> assign(:sidebar_collapsed, false)
      |> assign(:zen_mode, false)
      |> assign(:active_panel, nil)
      |> assign(:script_selection, nil)
      |> assign(:script_form, nil)
      |> assign(:script_mode, nil)
      |> assign(:script_harnesses, [])
      |> stream(:custom_scripts, [], dom_id: &"custom-script-#{&1["id"]}")
      |> stream(:script_harnesses_list, [], dom_id: &"script-harness-#{&1["id"]}")
      |> assign(:selected_host_id, default_host)
      |> assign(:host_generation, 0)
      |> assign(:host_revision, nil)
      |> assign(:pending_focus_block, nil)
      |> assign(:hosts, HostRegistry.list_public())
      |> assign(:activity_index, ActivityService.snapshot())
      |> assign(:activity_filter, "all")
      |> assign(:forwards, [])
      |> assign(:detected_ports, [])
      |> assign(:upstream_action_ids, [])
      |> assign(:transfers, [])
      |> assign(:panel_error, nil)
      |> assign(:panel_notice, nil)
      |> assign(:ghostty_import_error, nil)
      |> assign(:ghostty_import_notice, nil)
      |> assign(:host_form_open, false)
      |> assign(:host_form_editing_id, nil)
      |> assign(:host_form_kind, "ssh")
      |> assign(:host_form, blank_host_form())
      |> assign(:host_test_results, %{})
      |> assign(:ssh_statuses, %{})

    if connected?(socket) do
      params = get_connect_params(socket) || %{}

      selected =
        case params["workspace_session"] do
          id when is_binary(id) and byte_size(id) <= 128 -> id
          _ -> nil
        end

      {:ok, ctrl} =
        WorkspaceController.start_link(
          owner_pid: self(),
          host_id: default_host,
          selected_session_id: selected
        )

      Phoenix.PubSub.subscribe(RexWeb.PubSub, ActivityService.topic())

      {:ok, assign(socket, :controller, ctrl)}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_params(params, _uri, socket)
      when not is_map_key(params, "host_id") do
    case HostRegistry.default_host_id() do
      nil ->
        socket =
          if socket.assigns.selected_host_id do
            socket
            |> switch_controller_host(nil, nil, nil)
            |> assign(:connection_status, :disconnected)
          else
            socket
          end

        {:noreply, assign(socket, :error_banner, nil)}

      host_id ->
        load_workspace_params(socket, host_id, params)
    end
  end

  def handle_params(%{"host_id" => host_id} = params, _uri, socket) do
    load_workspace_params(socket, host_id, params)
  end

  defp load_workspace_params(socket, host_id, params) do
    session_id = Map.get(params, "session_id")
    window_id = Map.get(params, "window_id")
    block_id = Map.get(params, "block_id")

    pending_dest =
      if is_binary(session_id) and (is_binary(window_id) or is_binary(block_id)) do
        %{
          host_id: host_id,
          session_id: session_id,
          window_id: window_id,
          block_id: block_id
        }
      else
        nil
      end

    socket =
      case HostRegistry.fetch_enabled(host_id) do
        {:ok, _host} ->
          if host_id != socket.assigns.selected_host_id do
            socket
            |> switch_controller_host(host_id, session_id, pending_dest)
            |> assign(:error_banner, nil)
          else
            socket
            |> maybe_apply_deep_link(params, pending_dest)
            |> assign(:selected_host_id, host_id)
            |> assign(:error_banner, nil)
          end

        {:error, reason} ->
          socket
          |> switch_controller_host(host_id, nil, nil)
          |> assign(:error_banner, "Requested host '#{host_id}' is unavailable (#{reason})")
      end

    {:noreply, socket}
  end

  defp maybe_apply_deep_link(socket, %{"session_id" => sid} = params, pending_dest)
       when is_binary(sid) do
    ctrl = socket.assigns.controller

    cond do
      is_nil(ctrl) or socket.assigns.connection_status != :connected or socket.assigns.stale? ->
        assign(socket, :pending_focus_block, pending_dest)

      socket.assigns.selected_session_id != sid ->
        _ = WorkspaceController.select_session(ctrl, sid)
        assign(socket, :pending_focus_block, pending_dest)

      true ->
        if wid = Map.get(params, "window_id"),
          do: _ = WorkspaceController.focus_window(ctrl, wid)

        if bid = Map.get(params, "block_id"),
          do: _ = WorkspaceController.focus_block(ctrl, bid)

        socket
        |> assign(:pending_focus_block, nil)
        |> then(fn s ->
          if is_binary(Map.get(params, "block_id")),
            do: restore_terminal_focus(s, Map.get(params, "block_id")),
            else: s
        end)
    end
  end

  defp maybe_apply_deep_link(socket, _params, _pending_dest), do: socket

  # --- Async SSH Operations ---

  @impl true
  def handle_async({:test_host_connection, host_id}, {:ok, outcome}, socket) do
    result =
      case outcome do
        {:ok, info} ->
          Map.put(info, :status, :ok)

        {:pending_host_key, key_info} ->
          %{status: :pending_host_key, key_info: key_info}

        {:error, reason} ->
          %{status: :error, message: format_host_error(reason)}
      end

    {:noreply,
     socket
     |> assign(:hosts, HostRegistry.list_public())
     |> assign(:ssh_statuses, safe_ssh_statuses())
     |> assign(:host_test_results, Map.put(socket.assigns.host_test_results, host_id, result))
     |> assign(:panel_notice, nil)
     |> assign(:panel_error, nil)}
  end

  def handle_async({:test_host_connection, host_id}, {:exit, reason}, socket) do
    result = %{status: :error, message: format_host_error(reason)}

    {:noreply,
     socket
     |> assign(:hosts, HostRegistry.list_public())
     |> assign(:ssh_statuses, safe_ssh_statuses())
     |> assign(:host_test_results, Map.put(socket.assigns.host_test_results, host_id, result))
     |> assign(:panel_notice, nil)
     |> assign(:panel_error, nil)}
  end

  def handle_async({:connect_ssh_host, host_id}, {:ok, {:ok, _local_sock}}, socket) do
    if socket.assigns.selected_host_id == host_id && socket.assigns.controller do
      _ = WorkspaceController.refresh(socket.assigns.controller)
    end

    {:noreply,
     socket
     |> assign(:ssh_statuses, safe_ssh_statuses())
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, "Connected SSH tunnel for '#{host_id}'.")}
  end

  def handle_async({:connect_ssh_host, _host_id}, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:ssh_statuses, safe_ssh_statuses())
     |> assign(:panel_error, format_host_error(reason))
     |> assign(:panel_notice, nil)}
  end

  def handle_async({:connect_ssh_host, _host_id}, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:ssh_statuses, safe_ssh_statuses())
     |> assign(:panel_error, format_host_error(reason))
     |> assign(:panel_notice, nil)}
  end

  # --- Controller State Push ---

  @impl true
  def handle_info({:workspace_state, ws_state}, socket) do
    incoming_gen = Map.get(ws_state, :host_generation, 0)
    current_gen = Map.get(socket.assigns, :host_generation, 0)

    if incoming_gen < current_gen do
      # Fence out stale controller updates from a previous host generation
      {:noreply, socket}
    else
      incoming_host = Map.get(ws_state, :host_id, socket.assigns.selected_host_id)
      active_window = Layout.active_window(ws_state.view)
      statuses = Map.get(ws_state, :program_statuses, %{})

      activity_index =
        if ws_state.stale? and is_binary(incoming_host) do
          ActivityReducer.mark_host_stale(socket.assigns.activity_index, incoming_host)
        else
          socket.assigns.activity_index
        end

      context_changed? =
        incoming_gen > current_gen or
          incoming_host != socket.assigns.selected_host_id or
          ws_state.selected_session_id != socket.assigns.selected_session_id

      socket =
        socket
        |> assign(:host_generation, incoming_gen)
        |> assign(:host_revision, Map.get(ws_state, :host_revision))
        |> assign(:selected_host_id, incoming_host)
        |> assign(:connection_status, ws_state.connection_status)
        |> assign(:connection_error, ws_state.connection_error)
        |> assign(:server_version, ws_state.server_version)
        |> assign(:sessions, ws_state.sessions)
        |> assign(:selected_session_id, ws_state.selected_session_id)
        |> assign(:selection_notice, ws_state.selection_notice)
        |> assign(:view, ws_state.view)
        |> assign(:active_window, active_window)
        |> assign(:program_statuses, statuses)
        |> assign(:activity_index, activity_index)
        |> assign(:stale?, ws_state.stale?)
        |> then(fn s -> if context_changed?, do: assign(s, :pending_confirm, nil), else: s end)
        |> maybe_complete_pending_focus(ws_state)

      {:noreply, socket}
    end
  end

  def handle_info({:global_activity_update, reducer}, socket) do
    reconcile_pane_statuses(socket.assigns, reducer)
    {:noreply, assign(socket, :activity_index, reducer)}
  end

  def handle_info({:transfer_update, _transfer}, socket) do
    {:noreply,
     assign(
       socket,
       :transfers,
       TransferManager.list_transfers(socket.assigns.session_token || "")
     )}
  end

  def handle_info(
        {:upstream_client_action, %{host_id: hid, host_generation: gen, data: data} = envelope},
        socket
      )
      when is_binary(hid) and is_integer(gen) and is_map(data) do
    evt_sid = Map.get(envelope, :session_id)
    req_sid = Map.get(data, "session_id")
    client_pid = Map.get(envelope, :client)

    session_matches? =
      (is_nil(evt_sid) or evt_sid == socket.assigns.selected_session_id) and
        (is_nil(req_sid) or req_sid == socket.assigns.selected_session_id)

    cond do
      hid != socket.assigns.selected_host_id or
        gen != socket.assigns.host_generation or
        socket.assigns.connection_status != :connected or
        socket.assigns.stale? or
          not session_matches? ->
        # Fence out stale or cross-host/cross-session upstream actions without executing or replying
        {:noreply, socket}

      true ->
        call_id = Map.get(data, "call_id") || Map.get(data, :call_id)
        action_name = Map.get(data, "action") || Map.get(data, :action)
        args = Map.get(data, "args") || Map.get(data, :args) || %{}
        ctrl = socket.assigns.controller
        scoped_req_id = "#{hid}:#{call_id || System.unique_integer([:positive])}"

        event = %{
          source: :rex_client_event,
          request_id: scoped_req_id,
          action: action_name,
          args: if(is_map(args), do: args, else: %{})
        }

        ctx = Context.from_assigns(socket.assigns)

        {socket, reply_opts, seen} =
          case RexBridge.handle_upstream_event(
                 event,
                 ctx,
                 ctrl,
                 socket.assigns.upstream_action_ids
               ) do
            {:ok, res, next_seen} ->
              # Apply UI effects BEFORE acknowledging success to Rex
              next_socket =
                socket
                |> apply_ui_effect(Map.get(res, :ui_effect))
                |> then(fn s ->
                  if bid = Map.get(res, :focus_block_id),
                    do: restore_terminal_focus(s, bid),
                    else: s
                end)

              {next_socket, [result: nil], next_seen}

            {:error, reason, next_seen} ->
              {socket, [error: RexBridge.reply_for_error(reason)], next_seen}
          end

        if is_binary(call_id) and call_id != "" and ctrl do
          fence =
            [host_id: hid, host_generation: gen]
            |> then(fn f ->
              if is_pid(client_pid), do: Keyword.put(f, :client, client_pid), else: f
            end)

          _ = WorkspaceController.reply_client_event(ctrl, call_id, reply_opts, fence)
        end

        {:noreply, assign(socket, :upstream_action_ids, seen)}
    end
  end

  def handle_info({:upstream_client_action, _untrusted}, socket) do
    # Reject legacy/unfenced payloads without host identity & generation
    {:noreply, socket}
  end

  # --- Terminal Data-Plane Grant Issuance ---

  @impl true
  def handle_event(
        "request_terminal_grant",
        %{"session_id" => session_id, "block_id" => block_id} = params,
        socket
      ) do
    req_host = Map.get(params, "host_id")

    cond do
      is_binary(req_host) and req_host != socket.assigns.selected_host_id ->
        {:reply, %{error: "host_mismatch"}, socket}

      socket.assigns.stale? or socket.assigns.connection_status != :connected ->
        {:reply, %{error: "workspace_recovering"}, socket}

      socket.assigns.selected_session_id == session_id and
          Layout.has_terminal?(socket.assigns.view, block_id) ->
        case Auth.issue_grant(socket.assigns.session_token, %{
               host_id: socket.assigns.selected_host_id,
               host_revision: Map.get(socket.assigns, :host_revision),
               rex_session_id: session_id,
               block_id: block_id,
               writable: true,
               takeover: Map.get(params, "takeover") == true
             }) do
          {:ok, %{grant: grant, generation: generation}} ->
            {:reply, %{grant: grant, generation: generation}, socket}

          {:error, :grant_limit_reached} ->
            {:reply, %{error: "workspace_recovering"}, socket}

          {:error, _reason} ->
            {:reply, %{error: "unauthorized"}, redirect(socket, to: "/login")}
        end

      true ->
        {:reply, %{error: "unknown_target"}, socket}
    end
  end

  # --- Unified Action Dispatch & Command Palette (M8) ---

  @impl true
  def handle_event("dispatch_action", %{"action_id" => action_id} = params, socket) do
    args = Map.delete(params, "action_id")
    {:noreply, run_action(socket, action_id, args, close_palette?: true)}
  end

  def handle_event("dispatch_action", _params, socket) do
    {:noreply, assign(socket, :error_banner, "Unknown action")}
  end

  @impl true
  def handle_event("palette_toggle", _params, socket) do
    if socket.assigns.palette_open or not is_nil(socket.assigns.pending_confirm) do
      {:noreply, close_palette(socket)}
    else
      {:noreply, open_palette(socket)}
    end
  end

  @impl true
  def handle_event("palette_open", _params, socket) do
    {:noreply, open_palette(socket)}
  end

  @impl true
  def handle_event("palette_close", _params, socket) do
    socket =
      if socket.assigns.pending_input,
        do: assign(socket, :pending_input, nil),
        else: close_palette(socket)

    {:noreply, socket}
  end

  @impl true
  def handle_event("palette_search", %{"query" => query}, socket) when is_binary(query) do
    {:noreply, change_palette_query(socket, query)}
  end

  @impl true
  def handle_event("palette_move", %{"delta" => delta}, socket) when delta in [-1, 1] do
    entries = palette_entries(socket)
    selected = selected_palette_entry(entries, socket.assigns.palette_selected_id)
    available = Enum.filter(entries, & &1.available?)

    case available do
      [] ->
        {:noreply, socket}

      _ ->
        index = Enum.find_index(available, &(&1.id == selected.id))

        next =
          if index,
            do: Enum.at(available, Integer.mod(index + delta, length(available))),
            else: hd(available)

        {:noreply,
         socket |> assign(:palette_selected_id, next.id) |> push_event("palette:reveal", %{})}
    end
  end

  @impl true
  def handle_event("palette_submit", params, socket) do
    socket = change_palette_query(socket, Map.get(params, "query", socket.assigns.palette_query))

    case selected_palette_entry(palette_entries(socket), socket.assigns.palette_selected_id) do
      %{available?: true, action: action} ->
        {:noreply, trigger_palette_action(socket, action)}

      %{available?: false, unavailable_reason: reason} ->
        {:noreply, assign(socket, :error_banner, "Action unavailable: #{reason}")}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("palette_select", %{"action_id" => action_id}, socket) do
    case Registry.fetch(action_id) do
      {:ok, action} ->
        {:noreply, trigger_palette_action(socket, action)}

      :error ->
        {:noreply, assign(socket, :error_banner, "Unknown action")}
    end
  end

  @impl true
  def handle_event("cancel_palette_input", _params, socket) do
    {:noreply, assign(socket, :pending_input, nil)}
  end

  @impl true
  def handle_event("submit_palette_input", params, socket) do
    case socket.assigns.pending_input do
      %{action: action} ->
        socket =
          socket
          |> assign(:pending_input, nil)
          |> run_action(action.id, params, close_palette?: true)

        {:noreply, socket}

      nil ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("cancel_confirm", _params, socket) do
    {:noreply, close_palette(socket)}
  end

  @impl true
  def handle_event("confirm_pending_action", _params, socket) do
    case socket.assigns.pending_confirm do
      %{
        action: action,
        args: args,
        host_id: expected_host,
        session_id: expected_session,
        host_generation: expected_gen
      } ->
        if expected_host == socket.assigns.selected_host_id and
             expected_session == socket.assigns.selected_session_id and
             expected_gen == Map.get(socket.assigns, :host_generation, 0) and
             socket.assigns.connection_status == :connected and
             not socket.assigns.stale? do
          exact_args = Map.new(args, fn {k, v} -> {to_string(k), v} end)

          socket =
            socket
            |> assign(:pending_confirm, nil)
            |> run_action(action.id, exact_args, close_palette?: true, confirmed?: true)

          {:noreply, socket}
        else
          {:noreply,
           socket
           |> assign(:pending_confirm, nil)
           |> assign(:error_banner, "Confirmation expired: workspace context changed")}
        end

      nil ->
        {:noreply, socket}
    end
  end

  # --- Workspace Control Events ---

  @impl true
  def handle_event("refresh_workspace", _params, socket) do
    {:noreply, run_action(socket, "workspace.refresh", %{}, restore_focus?: false)}
  end

  @impl true
  def handle_event("select_session", %{"session_id" => session_id}, socket) do
    {:noreply,
     socket
     |> assign(:mobile_nav_open, false)
     |> run_action("session.select", %{"session_id" => session_id}, restore_focus?: false)}
  end

  @impl true
  def handle_event("create_session", params, socket) do
    args = %{"label" => Map.get(params, "label")}
    {:noreply, run_action(socket, "session.create", args, restore_focus?: false)}
  end

  @impl true
  def handle_event("destroy_session", %{"session_id" => session_id}, socket) do
    {:noreply,
     run_action(
       socket,
       "session.close",
       %{"session_id" => session_id},
       restore_focus?: false,
       confirmed?: false
     )}
  end

  @impl true
  def handle_event("create_window", _params, socket) do
    {:noreply, run_action(socket, "window.create", %{}, restore_focus?: false)}
  end

  @impl true
  def handle_event("select_window", %{"window_id" => window_id}, socket) do
    {:noreply,
     run_action(socket, "window.select", %{"window_id" => window_id}, restore_focus?: false)}
  end

  @impl true
  def handle_event("close_window", %{"window_id" => window_id}, socket) do
    {:noreply,
     run_action(
       socket,
       "window.close",
       %{"window_id" => window_id},
       restore_focus?: false,
       confirmed?: false
     )}
  end

  @impl true
  def handle_event("split_block", %{"block_id" => block_id, "direction" => dir_str}, socket) do
    action_id = if dir_str == "vertical", do: "pane.split_down", else: "pane.split_right"

    {:noreply, run_action(socket, action_id, %{"block_id" => block_id}, restore_focus?: false)}
  end

  @impl true
  def handle_event("focus_block", %{"block_id" => block_id}, socket) do
    if ctrl = socket.assigns.controller do
      _ = WorkspaceController.focus_block(ctrl, block_id)
    end

    {:noreply, socket}
  end

  @impl true
  def handle_event("close_block", %{"block_id" => block_id}, socket) do
    {:noreply,
     run_action(
       socket,
       "pane.close",
       %{"block_id" => block_id},
       restore_focus?: false,
       confirmed?: false
     )}
  end

  @impl true
  def handle_event(
        "resize_split",
        %{
          "first_block_id" => first_id,
          "second_block_id" => second_id,
          "direction" => dir_str,
          "ratio" => ratio
        },
        socket
      )
      when is_binary(first_id) and is_binary(second_id) and is_number(ratio) do
    if is_nil(socket.assigns.controller) do
      {:noreply, assign(socket, :error_banner, "Workspace not connected")}
    else
      direction = if dir_str == "vertical", do: :vertical, else: :horizontal

      case WorkspaceController.resize_split(
             socket.assigns.controller,
             first_id,
             second_id,
             direction,
             ratio * 1.0
           ) do
        :ok ->
          {:noreply, socket}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, "Resize split failed: #{reason}")}
      end
    end
  end

  @impl true
  def handle_event("resnapshot_block", %{"block_id" => block_id}, socket) do
    {:noreply,
     run_action(socket, "pane.resnapshot", %{"block_id" => block_id}, restore_focus?: false)}
  end

  @impl true
  def handle_event("takeover_block", %{"block_id" => block_id}, socket) do
    {:noreply,
     run_action(socket, "pane.takeover", %{"block_id" => block_id}, restore_focus?: false)}
  end

  @impl true
  def handle_event("zoom_block", %{"block_id" => block_id}, socket) do
    {:noreply, run_action(socket, "pane.zoom", %{"block_id" => block_id}, restore_focus?: false)}
  end

  @impl true
  def handle_event("start_rename_session", %{"session_id" => sid}, socket) do
    {:noreply, assign(socket, :renaming_session_id, sid)}
  end

  @impl true
  def handle_event("cancel_rename", _params, socket) do
    focus_id =
      case socket.assigns do
        %{renaming_session_id: id} when is_binary(id) -> "session-item-#{id}"
        %{renaming_window_id: id} when is_binary(id) -> "window-tab-#{id}"
        _ -> nil
      end

    socket =
      socket
      |> assign(:renaming_session_id, nil)
      |> assign(:renaming_window_id, nil)

    {:noreply,
     if(focus_id,
       do: push_event(socket, "workspace:focus_control", %{id: focus_id}),
       else: socket
     )}
  end

  @impl true
  def handle_event("submit_rename_session", %{"session_id" => sid, "label" => label}, socket)
      when is_binary(sid) and is_binary(label) do
    trimmed = String.trim(label)

    cond do
      is_nil(socket.assigns.controller) ->
        {:noreply, assign(socket, :error_banner, "Workspace not connected")}

      trimmed == "" or byte_size(trimmed) > 120 ->
        {:noreply,
         assign(socket, :error_banner, "Rename session failed: label must be 1–120 bytes")}

      true ->
        case WorkspaceController.rename_session(socket.assigns.controller, sid, trimmed) do
          :ok ->
            {:noreply, socket |> assign(:renaming_session_id, nil) |> assign(:error_banner, nil)}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, "Rename session failed: #{reason}")}
        end
    end
  end

  def handle_event("submit_rename_session", _params, socket) do
    {:noreply, assign(socket, :error_banner, "Rename session failed: invalid label")}
  end

  @impl true
  def handle_event("start_rename_window", %{"window_id" => wid}, socket) do
    {:noreply, assign(socket, :renaming_window_id, wid)}
  end

  @impl true
  def handle_event("submit_rename_window", %{"window_id" => wid, "label" => label}, socket)
      when is_binary(wid) and is_binary(label) do
    trimmed = String.trim(label)

    cond do
      is_nil(socket.assigns.controller) ->
        {:noreply, assign(socket, :error_banner, "Workspace not connected")}

      trimmed == "" or byte_size(trimmed) > 120 ->
        {:noreply, assign(socket, :error_banner, "Rename tab failed: label must be 1–120 bytes")}

      true ->
        case WorkspaceController.rename_window(socket.assigns.controller, wid, trimmed) do
          :ok ->
            {:noreply, socket |> assign(:renaming_window_id, nil) |> assign(:error_banner, nil)}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, "Rename tab failed: #{reason}")}
        end
    end
  end

  def handle_event("submit_rename_window", _params, socket) do
    {:noreply, assign(socket, :error_banner, "Rename tab failed: invalid label")}
  end

  @impl true
  def handle_event("toggle_search", %{"block_id" => block_id}, socket) do
    if socket.assigns.search_block_id == block_id do
      {:noreply,
       socket
       |> assign(:search_block_id, nil)
       |> assign(:search_query, "")
       |> push_event("terminal:search", %{block_id: block_id, action: "clear"})
       |> restore_terminal_focus(block_id)}
    else
      {:noreply, socket |> assign(:search_block_id, block_id) |> assign(:search_query, "")}
    end
  end

  @impl true
  def handle_event("search_next", %{"block_id" => block_id, "query" => query}, socket) do
    {:noreply,
     socket
     |> assign(:search_query, query)
     |> push_event("terminal:search", %{block_id: block_id, action: "next", query: query})}
  end

  @impl true
  def handle_event("search_prev", %{"block_id" => block_id}, socket) do
    {:noreply,
     push_event(socket, "terminal:search", %{
       block_id: block_id,
       action: "prev",
       query: socket.assigns.search_query
     })}
  end

  @impl true
  def handle_event("close_keymap", _params, socket) do
    {:noreply,
     socket
     |> assign(:keymap_open, false)
     |> assign(:keymap_error, nil)
     |> assign(:keymap_notice, nil)}
  end

  @impl true
  def handle_event("hydrate_keymap_overrides", %{"overrides" => raw}, socket) when is_map(raw) do
    valid =
      Enum.reduce(raw, %{}, fn
        {action_id, combo}, acc when is_binary(action_id) and is_binary(combo) ->
          with :ok <- Keymap.validate_override(combo, action_id),
               {:ok, canonical} <- Keymap.normalize_combo(combo) do
            Map.put(acc, action_id, canonical)
          else
            _ -> acc
          end

        _, acc ->
          acc
      end)

    {:noreply,
     assign(socket, :keymap_overrides, Map.merge(valid, socket.assigns.keymap_overrides))}
  end

  def handle_event("hydrate_keymap_overrides", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_event("save_keymap_override", %{"action_id" => action_id, "combo" => combo}, socket)
      when is_binary(action_id) and is_binary(combo) do
    with :ok <- Keymap.validate_override(combo, action_id),
         {:ok, canonical} <- Keymap.normalize_combo(combo) do
      overrides = Map.put(socket.assigns.keymap_overrides, action_id, canonical)

      effective =
        Enum.map(Keymap.defaults(), fn b ->
          if is_nil(b.prefix) and Map.has_key?(overrides, b.action_id),
            do: %{b | combo: Map.fetch!(overrides, b.action_id)},
            else: b
        end) ++
          for {aid, c} <- overrides,
              not Enum.any?(Keymap.defaults(), &(&1.action_id == aid and is_nil(&1.prefix))),
              do: %{combo: c, action_id: aid, context: :workspace, prefix: nil}

      conflict_note =
        case Enum.find(Keymap.detect_conflicts(effective), &(&1.key == {nil, canonical})) do
          %{actions: actions} ->
            others = Enum.reject(actions, &(&1 == action_id))
            " (replaces default for #{Enum.join(others, ", ")})"

          nil ->
            ""
        end

      {:noreply,
       socket
       |> assign(:keymap_overrides, overrides)
       |> assign(:keymap_error, nil)
       |> assign(:keymap_notice, "Saved #{canonical} for #{action_id}#{conflict_note}")
       |> push_event("keymap:overrides", %{overrides: overrides})}
    else
      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:keymap_notice, nil)
         |> assign(:keymap_error, "Shortcut rejected: #{reason}")}
    end
  end

  @impl true
  def handle_event("reset_keymap_overrides", _params, socket) do
    {:noreply,
     socket
     |> assign(:keymap_overrides, %{})
     |> assign(:keymap_error, nil)
     |> assign(:keymap_notice, "Restored default keyboard shortcuts")
     |> push_event("keymap:overrides", %{overrides: %{}})}
  end

  @impl true
  def handle_event(
        "reorder_window",
        %{"window_id" => wid, "before_window_id" => before_wid},
        socket
      )
      when is_binary(wid) do
    windows = (socket.assigns.view && socket.assigns.view.windows) || []
    valid_wid? = Enum.any?(windows, &(&1.id == wid))

    valid_before? =
      is_nil(before_wid) or
        (is_binary(before_wid) and before_wid != wid and
           Enum.any?(windows, &(&1.id == before_wid)))

    cond do
      not (valid_wid? and valid_before?) ->
        {:noreply, assign(socket, :error_banner, "Invalid tab reorder target")}

      is_nil(socket.assigns.controller) ->
        {:noreply, assign(socket, :error_banner, "Workspace not connected")}

      true ->
        case WorkspaceController.move_window(socket.assigns.controller, wid, before_wid) do
          :ok ->
            {:noreply, assign(socket, :error_banner, nil)}

          {:error, reason} ->
            {:noreply, assign(socket, :error_banner, "Move tab failed: #{reason}")}
        end
    end
  end

  @impl true
  def handle_event("layer_move", %{"layer_id" => lid, "x" => x, "y" => y}, socket)
      when is_binary(lid) and is_number(x) and is_number(y) do
    result =
      case socket.assigns.controller do
        nil -> {:error, "Workspace not connected"}
        ctrl -> WorkspaceController.move_layer(ctrl, lid, x, y)
      end

    case result do
      :ok ->
        {:reply, %{ok: true}, assign(socket, :error_banner, nil)}

      {:error, reason} ->
        {:reply, %{ok: false}, assign(socket, :error_banner, "Move layer failed: #{reason}")}
    end
  end

  @impl true
  def handle_event("dock_block", %{"block_id" => bid}, socket) when is_binary(bid) do
    result =
      case socket.assigns.controller do
        nil -> {:error, "Workspace not connected"}
        ctrl -> WorkspaceController.dock_block(ctrl, bid)
      end

    case result do
      :ok -> {:noreply, assign(socket, :error_banner, nil)}
      {:error, reason} -> {:noreply, assign(socket, :error_banner, "Dock pane failed: #{reason}")}
    end
  end

  @impl true
  def handle_event("layer_minimize", %{"layer_id" => lid}, socket) do
    if is_nil(socket.assigns.controller) do
      {:noreply, assign(socket, :error_banner, "Workspace not connected")}
    else
      case WorkspaceController.set_layer_state(socket.assigns.controller, lid, :minimized) do
        :ok ->
          {:noreply, assign(socket, :error_banner, nil)}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, "Minimize layer failed: #{reason}")}
      end
    end
  end

  @impl true
  def handle_event("layer_restore", %{"layer_id" => lid}, socket) do
    if is_nil(socket.assigns.controller) do
      {:noreply, assign(socket, :error_banner, "Workspace not connected")}
    else
      case WorkspaceController.set_layer_state(socket.assigns.controller, lid, :normal) do
        :ok ->
          {:noreply, assign(socket, :error_banner, nil)}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, "Restore layer failed: #{reason}")}
      end
    end
  end

  @impl true
  def handle_event("layer_raise", %{"layer_id" => lid}, socket) do
    if is_nil(socket.assigns.controller) do
      {:noreply, assign(socket, :error_banner, "Workspace not connected")}
    else
      case WorkspaceController.raise_layer(socket.assigns.controller, lid) do
        :ok ->
          {:noreply, assign(socket, :error_banner, nil)}

        {:error, reason} ->
          {:noreply, assign(socket, :error_banner, "Raise layer failed: #{reason}")}
      end
    end
  end

  @impl true
  def handle_event("layer_close", %{"layer_id" => lid}, socket) do
    {:noreply,
     run_action(
       socket,
       "layer.close",
       %{"layer_id" => lid},
       restore_focus?: false,
       confirmed?: false
     )}
  end

  @impl true
  def handle_event("filter_sessions", %{"query" => query}, socket) when is_binary(query) do
    {:noreply, assign(socket, :session_filter, query)}
  end

  def handle_event(
        "reorder_session",
        %{
          "session_id" => sid,
          "target_id" => target,
          "position" => position,
          "generation" => generation
        },
        %{assigns: %{controller: ctrl}} = socket
      )
      when is_pid(ctrl) and is_binary(sid) and is_binary(target) and is_integer(generation) and
             position in ["before", "after"] do
    error =
      case WorkspaceController.move_session(ctrl, generation, sid, target, position) do
        :ok ->
          nil

        {:error, :outcome_unknown} ->
          "Rex did not confirm the session move. Check the current order."

        {:error, "stale_host"} ->
          "The Rex host changed. Try moving the session again."

        {:error, "session_unavailable"} ->
          "The session is no longer available."

        {:error, _} ->
          "Could not move the session."
      end

    {:noreply, assign(socket, :error_banner, error)}
  end

  def handle_event("reorder_session", _, socket), do: {:noreply, socket}

  @impl true
  def handle_event("open_panel", %{"panel" => panel}, socket)
      when panel in ["appearance", "activity", "forwards", "custom_scripts"] do
    {:noreply, open_panel(socket, String.to_existing_atom(panel))}
  end

  def handle_event("new_custom_script", _, %{assigns: %{active_panel: :custom_scripts}} = socket) do
    {:noreply, open_script_form(socket, :edit, nil, %{"harness_id" => ""})}
  end

  def handle_event(
        "edit_script_harness",
        params,
        %{assigns: %{active_panel: :custom_scripts, script_mode: nil}} = socket
      ) do
    case Map.fetch(params, "id") do
      :error ->
        {:noreply, open_script_form(socket, :harness, nil, %{})}

      {:ok, id} ->
        case Enum.find(CustomScripts.harnesses(), &(&1["id"] == id)) do
          nil ->
            {:noreply, script_list(socket, script_error(:harness_changed))}

          harness ->
            {:noreply, open_script_form(socket, :harness, harness, Map.drop(harness, ["id"]))}
        end
    end
  end

  def handle_event(
        "save_script_harness",
        %{"script" => params},
        %{assigns: %{active_panel: :custom_scripts, script_mode: :harness}} = socket
      )
      when is_map(params) do
    case CustomScripts.save_harness(socket.assigns.script_selection, params) do
      :ok -> {:noreply, script_list(socket)}
      {:error, reason} -> {:noreply, script_form_error(socket, params, reason)}
    end
  end

  def handle_event(
        "delete_script_harness",
        _,
        %{
          assigns: %{
            active_panel: :custom_scripts,
            script_mode: :harness,
            script_selection: %{} = harness
          }
        } = socket
      ) do
    case CustomScripts.delete_harness(harness) do
      :ok ->
        {:noreply, script_list(socket)}

      {:error, :harness_changed} ->
        {:noreply, script_list(socket, script_error(:harness_changed))}

      {:error, _} ->
        {:noreply, assign(socket, :panel_error, "Could not delete the coding harness.")}
    end
  end

  def handle_event(
        "select_custom_script",
        %{"id" => id, "mode" => mode},
        %{assigns: %{active_panel: :custom_scripts}} = socket
      )
      when mode in ["edit", "run"] do
    socket = assign(socket, :script_harnesses, CustomScripts.harnesses())

    socket =
      case Enum.find(CustomScripts.list(), &(&1["id"] == id)) do
        nil ->
          script_list(socket, "This script was deleted in another tab.")

        script when mode == "edit" ->
          fields =
            script
            |> Map.take(["title", "script_prompt"])
            |> Map.put(
              "harness_id",
              script_default_harness(script, socket.assigns.script_harnesses)
            )

          open_script_form(socket, :edit, script, fields)

        script ->
          destination = socket.assigns.selected_session_id || ""

          open_script_form(socket, :run, script, %{
            "destination" => destination,
            "harness_id" => script_default_harness(script, socket.assigns.script_harnesses),
            "script_messages" => CustomScripts.draft_messages(nil)
          })
      end

    {:noreply, socket}
  end

  def handle_event(
        "cancel_custom_script",
        _,
        %{assigns: %{active_panel: :custom_scripts}} = socket
      ) do
    {:noreply, script_list(socket)}
  end

  def handle_event(
        "save_custom_script",
        %{"script" => params},
        %{assigns: %{active_panel: :custom_scripts, script_mode: :edit}} = socket
      )
      when is_map(params) do
    case CustomScripts.save(socket.assigns.script_selection, params) do
      :ok ->
        {:noreply, script_list(socket)}

      {:error, reason} ->
        {:noreply, script_form_error(socket, params, reason)}
    end
  end

  def handle_event(
        "change_custom_script_run",
        %{"script" => params},
        %{assigns: %{active_panel: :custom_scripts, script_mode: :run}} = socket
      )
      when is_map(params) do
    fields = Map.merge(socket.assigns.script_form.params, script_form_fields(params))
    {:noreply, assign(socket, script_form: to_form(fields, as: :script), panel_error: nil)}
  end

  def handle_event(
        "append_custom_script_message",
        _,
        %{assigns: %{active_panel: :custom_scripts, script_mode: :run}} = socket
      ) do
    fields = socket.assigns.script_form.params
    messages = fields["script_messages"]
    key = Enum.find(CustomScripts.message_keys(), &(not Map.has_key?(messages, &1)))

    fields =
      if key, do: Map.put(fields, "script_messages", Map.put(messages, key, "")), else: fields

    {:noreply, assign(socket, :script_form, to_form(fields, as: :script))}
  end

  def handle_event(
        "delete_custom_script",
        _,
        %{
          assigns: %{
            active_panel: :custom_scripts,
            script_mode: :edit,
            script_selection: %{} = script
          }
        } = socket
      ) do
    case CustomScripts.delete(script) do
      :ok -> {:noreply, script_list(socket)}
      {:error, :script_changed} -> {:noreply, script_list(socket, script_error(:script_changed))}
      {:error, _} -> {:noreply, assign(socket, :panel_error, "Could not delete the script.")}
    end
  end

  def handle_event(
        "launch_custom_script",
        %{"script" => params},
        %{assigns: %{active_panel: :custom_scripts, script_mode: :run, script_selection: script}} =
          socket
      )
      when is_map(params) do
    harnesses = CustomScripts.harnesses()
    harness = Enum.find(harnesses, &(&1["id"] == params["harness_id"]))

    with true <- script in CustomScripts.list(),
         {:ok, harness} <- current_script_harness(harness, socket.assigns.script_harnesses),
         {:ok, command} <-
           CustomScripts.command(
             harness,
             script,
             CustomScripts.draft_messages(params["script_messages"])
           ),
         {:ok, destination} <- script_destination(params["destination"], socket.assigns.sessions),
         {:ok, cwd_opts} <- script_cwd(params["cwd"]),
         ctrl when is_pid(ctrl) <- socket.assigns.controller,
         :ok <-
           WorkspaceController.launch_script(
             ctrl,
             destination,
             [label: script["title"], command: command] ++ cwd_opts
           ) do
      {:noreply, socket |> script_list() |> assign(:active_panel, nil)}
    else
      false ->
        {:noreply, script_list(socket, script_error(:script_changed))}

      {:error, :outcome_unknown} ->
        {:noreply, script_list(socket, script_error(:outcome_unknown))}

      {:error, :harness_changed} ->
        {:noreply,
         socket
         |> assign(:script_harnesses, harnesses)
         |> script_form_error(params, :harness_changed)}

      {:error, reason} ->
        {:noreply, script_form_error(socket, params, reason)}

      _ ->
        {:noreply, script_form_error(socket, params, :not_connected)}
    end
  end

  def handle_event(event, _, socket)
      when event in [
             "new_custom_script",
             "select_custom_script",
             "cancel_custom_script",
             "save_custom_script",
             "delete_custom_script",
             "edit_script_harness",
             "save_script_harness",
             "delete_script_harness",
             "change_custom_script_run",
             "append_custom_script_message",
             "launch_custom_script"
           ],
      do: {:noreply, socket}

  # --- M28 / M30 Settings -> Hosts Management ---

  def handle_event("open_add_host_form", _params, socket) do
    {:noreply,
     socket
     |> assign(:host_form_open, true)
     |> assign(:host_form_editing_id, nil)
     |> assign(:host_form_kind, "ssh")
     |> assign(:host_form, blank_host_form("ssh"))
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, nil)}
  end

  def handle_event("open_edit_host_form", %{"host_id" => host_id}, socket) do
    case HostRegistry.fetch(host_id) do
      {:ok, profile} ->
        kind_str = Atom.to_string(profile.kind)

        # Browser-safe fields only: never pre-fill server-side socket_path,
        # identity_file, known_hosts_path, or remote_socket_path.
        form =
          to_form(
            %{
              "id" => profile.id,
              "name" => profile.name,
              "kind" => kind_str,
              "socket_path" => "",
              "expected_host_id" => "",
              "ssh_host" => profile.ssh_host || "",
              "ssh_user" => profile.ssh_user || "",
              "ssh_port" => Integer.to_string(profile.ssh_port || 22),
              "remote_socket_path" => "",
              "identity_file" => "",
              "known_hosts_path" => "",
              "use_ssh_agent" => if(profile.use_ssh_agent, do: "true", else: "false")
            },
            as: :host
          )

        {:noreply,
         socket
         |> assign(:host_form_open, true)
         |> assign(:host_form_editing_id, profile.id)
         |> assign(:host_form_kind, kind_str)
         |> assign(:host_form, form)
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, nil)}

      {:error, _} ->
        {:noreply, assign(socket, :panel_error, "Host '#{host_id}' not found.")}
    end
  end

  def handle_event("close_host_form", _params, socket) do
    {:noreply,
     socket
     |> assign(:host_form_open, false)
     |> assign(:host_form_editing_id, nil)
     |> assign(:panel_error, nil)}
  end

  def handle_event("change_host_form_kind", %{"host" => params}, socket) when is_map(params) do
    kind = Map.get(params, "kind", socket.assigns.host_form_kind)

    {:noreply,
     socket
     |> assign(:host_form_kind, kind)
     |> assign(:host_form, to_form(params, as: :host))}
  end

  def handle_event("save_host_profile", %{"host" => params}, socket) when is_map(params) do
    editing_id = socket.assigns.host_form_editing_id

    merged =
      case editing_id && HostRegistry.fetch(editing_id) do
        {:ok, existing} ->
          %{
            "id" => existing.id,
            "name" => Map.get(params, "name", existing.name),
            "kind" => Map.get(params, "kind", Atom.to_string(existing.kind)),
            "enabled" => existing.enabled?,
            "socket_path" => keep_existing_if_blank(params["socket_path"], existing.socket_path),
            "expected_host_id" =>
              keep_existing_if_blank(params["expected_host_id"], existing.expected_host_id),
            "ssh_host" => Map.get(params, "ssh_host", existing.ssh_host),
            "ssh_user" => Map.get(params, "ssh_user", existing.ssh_user),
            "ssh_port" => Map.get(params, "ssh_port", existing.ssh_port),
            "remote_socket_path" =>
              keep_existing_if_blank(params["remote_socket_path"], existing.remote_socket_path),
            "identity_file" =>
              keep_existing_if_blank(params["identity_file"], existing.identity_file),
            "known_hosts_path" =>
              keep_existing_if_blank(params["known_hosts_path"], existing.known_hosts_path),
            "use_ssh_agent" => Map.get(params, "use_ssh_agent") in ["true", true]
          }

        _ ->
          Map.put(params, "use_ssh_agent", Map.get(params, "use_ssh_agent") in ["true", true])
      end

    case HostRegistry.put_profile(merged) do
      {:ok, profile} ->
        {:noreply,
         socket
         |> assign(:hosts, HostRegistry.list_public())
         |> assign(:ssh_statuses, safe_ssh_statuses())
         |> assign(:host_form_open, false)
         |> assign(:host_form_editing_id, nil)
         |> assign(:panel_error, nil)
         |> assign(:host_test_results, Map.delete(socket.assigns.host_test_results, profile.id))
         |> assign(:panel_notice, "Saved host '#{profile.name}'.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:host_form, to_form(params, as: :host))
         |> assign(:panel_error, format_host_error(reason))
         |> assign(:panel_notice, nil)}
    end
  end

  def handle_event("remove_host_profile", %{"host_id" => host_id}, socket) do
    case HostRegistry.remove_profile(host_id) do
      :ok ->
        {:noreply,
         socket
         |> assign(:hosts, HostRegistry.list_public())
         |> assign(:ssh_statuses, safe_ssh_statuses())
         |> assign(:host_test_results, Map.delete(socket.assigns.host_test_results, host_id))
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, "Removed host '#{host_id}'.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:panel_error, format_host_error(reason))
         |> assign(:panel_notice, nil)}
    end
  end

  def handle_event("set_default_host", %{"host_id" => host_id}, socket) do
    case HostRegistry.set_default_host(host_id) do
      :ok ->
        {:noreply,
         socket
         |> assign(:hosts, HostRegistry.list_public())
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, "Default host set to '#{host_id}'.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:panel_error, format_host_error(reason))
         |> assign(:panel_notice, nil)}
    end
  end

  def handle_event("test_host_connection", %{"host_id" => host_id}, socket) do
    {:noreply,
     socket
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, "Testing connection to '#{host_id}'…")
     |> start_async({:test_host_connection, host_id}, fn -> SSHManager.test_host(host_id) end)}
  end

  def handle_event("approve_ssh_host_key", %{"host_id" => host_id}, socket) do
    # Strictly use the server-stored pending key_info; never trust client-supplied key material
    case Map.get(socket.assigns.host_test_results, host_id) do
      %{status: :pending_host_key, key_info: key_info} ->
        case SSHManager.approve_host_key(host_id, key_info) do
          :ok ->
            {:noreply,
             socket
             |> assign(
               :host_test_results,
               Map.delete(socket.assigns.host_test_results, host_id)
             )
             |> assign(:panel_error, nil)
             |> assign(
               :panel_notice,
               "Approved SSH host key for '#{host_id}'. Click Test or Connect to continue."
             )}

          {:error, reason} ->
            {:noreply, assign(socket, :panel_error, format_host_error(reason))}
        end

      _ ->
        {:noreply,
         assign(socket, :panel_error, "No pending SSH host key to approve for '#{host_id}'.")}
    end
  end

  def handle_event(
        "pin_rex_host_id",
        %{"host_id" => host_id, "observed_host_id" => observed_id},
        socket
      ) do
    with %{status: :ok, observed_host_id: ^observed_id, revision: revision} <-
           Map.get(socket.assigns.host_test_results, host_id),
         {:ok, %{revision: ^revision} = existing} <- HostRegistry.fetch(host_id),
         updated <-
           existing
           |> RexWeb.HostProfile.to_storage_map()
           |> then(fn m ->
             Map.merge(m.config, %{
               "id" => existing.id,
               "name" => existing.name,
               "kind" => Atom.to_string(existing.kind),
               "enabled" => existing.enabled?,
               "expected_host_id" => observed_id
             })
           end),
         {:ok, _} <- HostRegistry.put_profile_if_current(updated, revision) do
      {:noreply,
       socket
       |> assign(:hosts, HostRegistry.list_public())
       |> assign(:panel_error, nil)
       |> assign(:host_test_results, Map.delete(socket.assigns.host_test_results, host_id))
       |> assign(:panel_notice, "Pinned Rex host identity for '#{host_id}'.")}
    else
      _ ->
        {:noreply,
         assign(
           socket,
           :panel_error,
           "Unable to pin Rex host identity; re-run Test Connection first."
         )}
    end
  end

  def handle_event("reset_ssh_trust", %{"host_id" => host_id}, socket) do
    case SSHManager.reset_host_trust(host_id) do
      :ok ->
        {:noreply,
         socket
         |> assign(:ssh_statuses, safe_ssh_statuses())
         |> assign(:host_test_results, Map.delete(socket.assigns.host_test_results, host_id))
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, "Reset SSH host-key trust for '#{host_id}'.")}

      {:error, reason} ->
        {:noreply, assign(socket, :panel_error, format_host_error(reason))}
    end
  end

  def handle_event("connect_ssh_host", %{"host_id" => host_id}, socket) do
    {:noreply,
     socket
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, "Connecting SSH tunnel for '#{host_id}'…")
     |> start_async({:connect_ssh_host, host_id}, fn -> SSHManager.ensure_tunnel(host_id) end)}
  end

  def handle_event("disconnect_ssh_host", %{"host_id" => host_id}, socket) do
    :ok = SSHManager.disconnect(host_id)

    {:noreply,
     socket
     |> assign(:ssh_statuses, safe_ssh_statuses())
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, "Disconnected SSH tunnel for '#{host_id}'.")}
  end

  @impl true
  def handle_event("close_panel", _params, socket) do
    {:noreply,
     socket
     |> assign(:active_panel, nil)
     |> assign(script_selection: nil, script_form: nil, script_mode: nil)
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, nil)
     |> assign(:ghostty_import_error, nil)
     |> assign(:ghostty_import_notice, nil)}
  end

  @impl true
  def handle_event("import_ghostty_theme", %{"theme_text" => text}, socket) do
    case Preferences.import_ghostty_theme(text) do
      {:ok, theme} ->
        {:noreply,
         socket
         |> assign(:ghostty_import_error, nil)
         |> assign(:ghostty_import_notice, "Ghostty theme imported and applied locally.")
         |> push_event("prefs:custom_theme", theme)}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:ghostty_import_notice, nil)
         |> assign(:ghostty_import_error, "Theme import rejected: #{reason}")}
    end
  end

  @impl true
  def handle_event("filter_activity", %{"group" => group}, socket)
      when group in ["all", "working", "attention", "finished"] do
    {:noreply, assign(socket, :activity_filter, group)}
  end

  @impl true
  def handle_event("select_host", %{"host_id" => host_id}, socket) when is_binary(host_id) do
    case HostRegistry.fetch_enabled(host_id) do
      {:ok, _host} ->
        {:noreply,
         socket
         |> switch_controller_host(host_id, nil, nil)
         |> assign(:active_panel, nil)
         |> assign(:error_banner, nil)}

      {:error, reason} ->
        {:noreply, assign(socket, :error_banner, "Host '#{host_id}' is unavailable (#{reason})")}
    end
  end

  @impl true
  def handle_event(
        "jump_to_activity",
        %{"host_id" => hid, "session_id" => sid, "block_id" => bid},
        socket
      )
      when is_binary(hid) and is_binary(sid) and is_binary(bid) do
    case HostRegistry.fetch_enabled(hid) do
      {:ok, _host} ->
        if hid != socket.assigns.selected_host_id do
          pending = %{host_id: hid, session_id: sid, block_id: bid}

          {:noreply,
           socket
           |> switch_controller_host(hid, sid, pending)
           |> assign(:active_panel, nil)
           |> assign(:error_banner, nil)}
        else
          ctrl = socket.assigns.controller

          cond do
            is_nil(ctrl) ->
              {:noreply,
               assign(socket, :error_banner, "Cannot navigate: workspace not connected")}

            socket.assigns.selected_session_id != sid ->
              case WorkspaceController.select_session(ctrl, sid) do
                :ok ->
                  {:noreply,
                   socket
                   |> assign(:active_panel, nil)
                   |> assign(:pending_focus_block, %{
                     host_id: hid,
                     session_id: sid,
                     block_id: bid
                   })
                   |> assign(:error_banner, nil)}

                {:error, _reason} ->
                  {:noreply,
                   assign(
                     socket,
                     :error_banner,
                     "Cannot navigate: session '#{sid}' is no longer available on host '#{hid}'"
                   )}
              end

            true ->
              case WorkspaceController.focus_block(ctrl, bid) do
                :ok ->
                  {:noreply,
                   socket
                   |> assign(:active_panel, nil)
                   |> assign(:error_banner, nil)
                   |> restore_terminal_focus(bid)}

                {:error, _reason} ->
                  {:noreply,
                   assign(
                     socket,
                     :error_banner,
                     "Cannot navigate: pane '#{bid}' is no longer available"
                   )}
              end
          end
        end

      {:error, reason} ->
        {:noreply,
         assign(
           socket,
           :error_banner,
           "Cannot navigate: host '#{hid}' is unavailable (#{reason})"
         )}
    end
  end

  def handle_event("jump_to_activity", _params, socket) do
    {:noreply, assign(socket, :error_banner, "Cannot navigate: missing host identity")}
  end

  @impl true
  def handle_event("refresh_detected_ports", _params, socket) do
    detected =
      with ctrl when is_pid(ctrl) <- socket.assigns.controller,
           %{focused_block_id: bid} when is_binary(bid) <- socket.assigns.active_window,
           {:ok, ports} <- WorkspaceController.terminal_ports(ctrl, bid) do
        ports
      else
        _ -> []
      end

    {:noreply, assign(socket, :detected_ports, detected)}
  end

  @impl true
  def handle_event(
        "create_loopback_forward",
        %{"target_port" => tp_str, "listen_port" => lp_str},
        socket
      ) do
    with {tp, ""} <- Integer.parse(String.trim(tp_str)),
         {lp, ""} <- Integer.parse(String.trim(lp_str)),
         {:ok, fwd} <-
           ForwardManager.register_forward(socket.assigns.session_token || "", %{
             host_id: socket.assigns.selected_host_id,
             session_id: socket.assigns.selected_session_id,
             target_port: tp,
             listen_port: lp
           }) do
      {:noreply,
       socket
       |> assign(:panel_error, nil)
       |> assign(
         :panel_notice,
         "Registered loopback forward #{fwd.listen_host}:#{fwd.listen_port} → 127.0.0.1:#{fwd.target_port}"
       )
       |> assign(:forwards, ForwardManager.list_forwards(socket.assigns.session_token || ""))}
    else
      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:panel_notice, nil)
         |> assign(:panel_error, "Forward rejected: #{reason}")}

      _ ->
        {:noreply,
         socket
         |> assign(:panel_notice, nil)
         |> assign(:panel_error, "Invalid port numbers")}
    end
  end

  @impl true
  def handle_event("close_loopback_forward", %{"forward_id" => fid}, socket) do
    token = socket.assigns.session_token || ""

    socket =
      case ForwardManager.close_forward(token, fid) do
        :ok ->
          socket
          |> assign(:panel_error, nil)
          |> assign(:panel_notice, "Closed forward #{fid}")

        {:error, :cleanup_unknown} ->
          socket
          |> assign(:panel_notice, nil)
          |> assign(
            :panel_error,
            "Forward #{fid} cleanup outcome is unknown; verify listener status on the Rex host"
          )

        {:error, reason} ->
          socket
          |> assign(:panel_notice, nil)
          |> assign(:panel_error, "Failed to close forward #{fid}: #{reason}")
      end

    {:noreply, assign(socket, :forwards, ForwardManager.list_forwards(token))}
  end

  @impl true
  def handle_event("start_file_download", %{"remote_path" => path}, socket) do
    focused_block =
      case socket.assigns.active_window do
        %{focused_block_id: id} when is_binary(id) -> id
        %{terminal_ids: [first | _]} -> first
        _ -> nil
      end

    case TransferManager.start_download(
           socket.assigns.session_token || "",
           %{
             host_id: socket.assigns.selected_host_id,
             session_id: socket.assigns.selected_session_id,
             block_id: focused_block,
             remote_path: path
           },
           notify_pid: self()
         ) do
      {:ok, tr} ->
        {:noreply,
         socket
         |> assign(:panel_error, nil)
         |> assign(:panel_notice, "Started download for #{tr.filename}")
         |> assign(:transfers, TransferManager.list_transfers(socket.assigns.session_token || ""))}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:panel_notice, nil)
         |> assign(:panel_error, "Download rejected: #{reason}")}
    end
  end

  @impl true
  def handle_event("cancel_file_download", %{"transfer_id" => tid}, socket) do
    notice =
      case TransferManager.cancel_transfer(socket.assigns.session_token || "", tid) do
        :ok -> "Cancelled transfer #{tid}"
        {:error, _} -> "Transfer is no longer available to cancel."
      end

    {:noreply,
     socket
     |> assign(:panel_error, nil)
     |> assign(:panel_notice, notice)
     |> assign(:transfers, TransferManager.list_transfers(socket.assigns.session_token || ""))}
  end

  @impl true
  def handle_event("dismiss_error", _params, socket) do
    {:noreply, assign(socket, :error_banner, nil)}
  end

  @impl true
  def handle_event("toggle_mobile_nav", _params, socket) do
    {:noreply, assign(socket, :mobile_nav_open, not socket.assigns.mobile_nav_open)}
  end

  @impl true
  def handle_event("close_mobile_nav", _params, socket) do
    {:noreply, assign(socket, :mobile_nav_open, false)}
  end

  @impl true
  def handle_event("toggle_mobile_tiled_view", _params, socket) do
    {:noreply, assign(socket, :mobile_tiled_view, not socket.assigns.mobile_tiled_view)}
  end

  @impl true
  def handle_event("toggle_sidebar", _params, socket) do
    {:noreply, assign(socket, :sidebar_collapsed, not socket.assigns.sidebar_collapsed)}
  end

  @impl true
  def handle_event("toggle_zen_mode", _params, socket) do
    {:noreply, assign(socket, :zen_mode, not socket.assigns.zen_mode)}
  end

  @impl true
  def handle_event("open_activity_filtered", %{"group" => group}, socket)
      when group in ["all", "working", "attention", "finished"] do
    socket =
      socket
      |> assign(:activity_filter, group)
      |> open_panel(:activity)

    {:noreply, socket}
  end

  @impl true
  def render(assigns) do
    activity_counts = ActivityReducer.counts(assigns.activity_index)
    enabled_hosts = Enum.filter(assigns.hosts, & &1.enabled?)
    pane_statuses = if(assigns.stale?, do: %{}, else: assigns.program_statuses)

    session_statuses =
      assigns.activity_index
      |> ActivityReducer.session_statuses(assigns.selected_host_id)
      |> merge_selected_session_status(
        assigns.selected_session_id,
        assigns.view,
        assigns.stale?,
        pane_statuses
      )

    assigns =
      assign(assigns,
        overlay_id: workspace_overlay(assigns),
        pane_statuses: pane_statuses,
        session_statuses: session_statuses,
        visible_sessions: filter_sessions(assigns.sessions, assigns.session_filter),
        selected_host: Enum.find(assigns.hosts, &(&1.id == assigns.selected_host_id)),
        enabled_hosts: enabled_hosts,
        activity_counts: activity_counts
      )

    entries = if assigns.palette_open, do: palette_entries(assigns), else: []

    assigns =
      assign(assigns,
        palette_entries: entries,
        palette_selection: selected_palette_entry(entries, assigns.palette_selected_id)
      )

    ~H"""
    <div
      id="rexweb-workspace"
      phx-hook="WorkspaceSelection"
      data-session-id={@selected_session_id}
      data-overlay={@overlay_id}
      data-zen={to_string(@zen_mode)}
      class="rex-workspace h-dvh w-full flex flex-col overflow-hidden font-sans"
    >
      <header
        :if={not @zen_mode}
        class="rex-topbar h-11 lg:h-12 shrink-0 border-b px-2.5 lg:px-4 flex items-center justify-between text-xs gap-2 lg:gap-3"
      >
        <div class="flex items-center gap-1.5 lg:gap-2.5 min-w-0">
          <button
            type="button"
            phx-click="toggle_mobile_nav"
            aria-label="Toggle sessions drawer"
            aria-expanded={to_string(@mobile_nav_open)}
            aria-controls="workspace-sessions"
            data-testid="mobile-nav-btn"
            class="rex-control lg:hidden inline-flex size-8 items-center justify-center rounded-lg"
          >
            <.ui_icon name={:menu} class="size-4" />
          </button>
          <button
            type="button"
            phx-click="toggle_sidebar"
            aria-label="Toggle sessions sidebar"
            aria-pressed={to_string(not @sidebar_collapsed)}
            aria-controls="workspace-sessions"
            data-testid="toggle-sidebar-btn"
            title={if @sidebar_collapsed, do: "Show sidebar", else: "Collapse sidebar"}
            class="rex-quiet-control hidden lg:inline-flex size-7 items-center justify-center rounded-md"
          >
            <.ui_icon name={:sidebar} class="size-4" />
          </button>
          <div class="flex shrink-0 items-center gap-1.5">
            <img src={~p"/images/rexweb-192.png"} alt="" width="24" height="24" class="rounded-md" />
            <span class="hidden sm:inline text-sm font-semibold tracking-tight">RexWeb</span>
          </div>
          <span
            :if={@view}
            class="lg:hidden rex-text-muted truncate max-w-[150px] font-medium"
          >
            {@view.label}
          </span>
          <span
            :if={@server_version}
            class="hidden xl:inline truncate border-l rex-border pl-2.5 font-mono text-[11px] rex-text-muted"
            data-testid="server-version"
          >
            Rex {@server_version["rex_version"]} (API rev {@server_version["api_revision"]})
          </span>
          <span
            :if={@connection_error}
            class="text-rose-400 truncate"
            data-testid="connection-error"
          >
            {@connection_error}
          </span>
          <span
            :if={@selection_notice}
            role="status"
            data-testid="selection-notice"
            class="min-w-0 truncate text-amber-400"
          >
            {@selection_notice}
          </span>
          <span
            data-keymap-prefix-badge
            hidden
            class="rex-badge-accent rounded-md px-1.5 py-0.5 text-[11px] font-mono"
          >
            PREFIX ^⇧X
          </span>
          <span
            :if={@stale?}
            class="rex-badge-warn rounded-md px-1.5 py-0.5 text-[11px]"
          >
            Resyncing…
          </span>
        </div>

        <div class="flex items-center gap-1 lg:gap-1.5 shrink-0">
          <div
            :if={@activity_counts.attention > 0 || @activity_counts.working > 0}
            data-testid="topbar-activity-pill"
            class="hidden sm:flex items-center gap-1 mr-0.5"
          >
            <button
              :if={@activity_counts.attention > 0}
              type="button"
              phx-click="open_activity_filtered"
              phx-value-group="attention"
              title="View panes needing attention"
              class="rex-badge-warn inline-flex items-center gap-1.5 rounded-full px-2.5 py-0.5 text-[11px] font-medium hover:opacity-90 transition-opacity cursor-pointer"
            >
              <span class="size-1.5 rounded-full bg-current" aria-hidden="true" />
              {@activity_counts.attention} attention
            </button>
            <button
              :if={@activity_counts.working > 0}
              type="button"
              phx-click="open_activity_filtered"
              phx-value-group="working"
              title="View working agents"
              class="rex-badge-info inline-flex items-center gap-1.5 rounded-full px-2.5 py-0.5 text-[11px] font-medium hover:opacity-90 transition-opacity cursor-pointer"
            >
              <span class="size-1.5 rounded-full bg-current animate-pulse" aria-hidden="true" />
              {@activity_counts.working} working
            </button>
          </div>

          <button
            type="button"
            phx-click="open_panel"
            phx-value-panel="custom_scripts"
            id="open-custom-scripts"
            aria-haspopup="dialog"
            title="Custom scripts & coding harnesses"
            class="rex-quiet-control inline-flex items-center gap-1.5 min-h-8 rounded-md px-2 py-1 lg:min-h-7 cursor-pointer"
          >
            <.ui_icon name={:script} class="size-3.5" />
            <span>Custom scripts</span>
          </button>

          <button
            type="button"
            phx-click="open_panel"
            phx-value-panel="appearance"
            data-testid="open-appearance-btn"
            title="Appearance & Theme Settings"
            class="rex-quiet-control hidden lg:inline-flex items-center gap-1.5 rounded-md px-2 py-1"
          >
            <.ui_icon name={:theme} class="size-3.5" />
            <span>Theme</span>
          </button>
          <button
            type="button"
            phx-click="open_panel"
            phx-value-panel="activity"
            data-testid="open-activity-btn"
            title="Hosts & Activity Center"
            class="rex-quiet-control hidden lg:inline-flex items-center gap-1.5 rounded-md px-2 py-1"
          >
            <.ui_icon name={:server} class="size-3.5" />
            <span>Hosts</span>
          </button>
          <button
            type="button"
            phx-click="open_panel"
            phx-value-panel="forwards"
            data-testid="open-forwards-btn"
            title="Port Forwards & Downloads"
            class="rex-quiet-control hidden lg:inline-flex items-center gap-1.5 rounded-md px-2 py-1"
          >
            <.ui_icon name={:forwards} class="size-3.5" />
            <span>Forwards</span>
          </button>
          <button
            type="button"
            phx-click="palette_open"
            id="workspace-palette-button"
            data-testid="open-palette-btn"
            title="Open Command Palette (Ctrl+Shift+P)"
            class="rex-control flex min-h-8 items-center gap-1.5 rounded-md px-2.5 lg:min-h-7"
          >
            <.ui_icon name={:command} class="size-3.5" />
            <span>Palette</span>
            <kbd class="rex-kbd hidden sm:inline rounded px-1 text-[10px]">
              Ctrl ⇧ P
            </kbd>
          </button>
          <button
            type="button"
            phx-click="toggle_zen_mode"
            data-testid="toggle-zen-btn"
            title="Zen Focus Mode (hide chrome)"
            aria-label="Enter Zen Focus Mode"
            class="rex-quiet-control inline-flex size-8 lg:size-7 items-center justify-center rounded-md"
          >
            <.ui_icon name={:zen} class="size-3.5" />
          </button>
          <form action="/logout" method="post" class="inline">
            <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
            <button
              type="submit"
              data-testid="logout-btn"
              title="Sign out"
              class="rex-quiet-control inline-flex items-center gap-1 min-h-8 rounded-md px-2 lg:min-h-7 hover:text-rose-300"
            >
              <.ui_icon name={:logout} class="size-3.5" />
              <span class="hidden sm:inline">Sign out</span>
            </button>
          </form>
        </div>
      </header>

      <div
        :if={@error_banner}
        role="alert"
        class="rex-alert-error shrink-0 border-x-0 border-t-0 px-4 py-2 text-xs flex items-center justify-between gap-3"
      >
        <span class="min-w-0 wrap-anywhere">{@error_banner}</span>
        <button
          type="button"
          phx-click="dismiss_error"
          aria-label="Dismiss error"
          class="size-7 shrink-0 opacity-80 hover:opacity-100 cursor-pointer"
        >
          ×
        </button>
      </div>

      <div class="relative flex-1 flex min-h-0">
        <div
          :if={@mobile_nav_open}
          phx-click="close_mobile_nav"
          aria-hidden="true"
          data-testid="mobile-nav-backdrop"
          class="lg:hidden fixed inset-0 z-30 bg-black/60"
        />

        <aside
          id="workspace-sessions"
          aria-label="Sessions"
          tabindex="-1"
          data-mobile-overlay
          data-dismiss-event="close_mobile_nav"
          data-testid="sessions-sidebar"
          class={[
            "rex-sidebar shrink-0 border-r flex-col min-h-0",
            cond do
              @zen_mode ->
                "hidden"

              @mobile_nav_open ->
                "fixed inset-y-0 left-0 z-40 flex w-72 max-w-[85vw] shadow-2xl lg:static lg:w-60 lg:shadow-none"

              @sidebar_collapsed ->
                "hidden"

              true ->
                "hidden lg:flex lg:w-60"
            end
          ]}
        >
          <div
            data-testid="sidebar-host-switcher"
            class="rex-sidebar-heading border-b rex-border px-2.5 pb-2.5 space-y-1.5"
          >
            <div class="flex items-center justify-between gap-1">
              <span class="text-[10px] font-semibold uppercase tracking-wider rex-text-muted">
                Host
              </span>
              <div class="flex items-center gap-1">
                <button
                  type="button"
                  phx-click="open_panel"
                  phx-value-panel="activity"
                  title="Manage hosts & activity"
                  class="rex-quiet-control rounded px-1.5 py-0.5 text-[10px]"
                >
                  Manage
                </button>
                <button
                  type="button"
                  phx-click="close_mobile_nav"
                  aria-label="Close sessions drawer"
                  data-overlay-focus
                  class="rex-control lg:hidden inline-flex size-8 items-center justify-center rounded-md"
                >
                  <.ui_icon name={:close} class="size-4" />
                </button>
              </div>
            </div>

            <div :if={length(@enabled_hosts) > 1} class="flex items-center gap-1.5">
              <span
                aria-hidden="true"
                class={[
                  "rex-status-dot shrink-0",
                  cond do
                    @connection_status == :connected -> "rex-status-online"
                    @connection_status == :connecting -> "rex-status-connecting"
                    true -> nil
                  end
                ]}
              />
              <form id="sidebar-host-form" phx-change="select_host" class="min-w-0 flex-1">
                <select
                  name="host_id"
                  aria-label="Active Rex host"
                  data-testid="sidebar-host-select"
                  class="rex-input w-full rounded-md px-2 py-1 text-xs font-medium truncate"
                >
                  <option
                    :for={h <- @enabled_hosts}
                    value={h.id}
                    selected={h.id == @selected_host_id}
                  >
                    {h.name}
                  </option>
                </select>
              </form>
            </div>

            <button
              :if={length(@enabled_hosts) <= 1}
              type="button"
              phx-click="open_panel"
              phx-value-panel="activity"
              class="rex-control w-full flex items-center justify-between gap-2 rounded-md px-2 py-1.5 text-left text-xs"
            >
              <span class="flex min-w-0 items-center gap-1.5">
                <span
                  aria-hidden="true"
                  class={[
                    "rex-status-dot shrink-0",
                    cond do
                      @connection_status == :connected -> "rex-status-online"
                      @connection_status == :connecting -> "rex-status-connecting"
                      true -> nil
                    end
                  ]}
                />
                <span class="truncate font-medium">
                  {if @selected_host, do: @selected_host.name, else: "Add a Rex host…"}
                </span>
              </span>
              <.ui_icon name={:chevron_down} class="size-3.5 shrink-0 rex-text-muted" />
            </button>
          </div>

          <div class="flex items-center justify-between gap-2 px-3 pt-2.5 pb-2">
            <h2 class="text-[11px] font-semibold uppercase tracking-wider rex-text-muted">
              Sessions
            </h2>
            <button
              :if={@connection_status == :connected}
              type="button"
              phx-click="create_session"
              data-testid="new-session-btn"
              class="rex-primary inline-flex items-center gap-1 min-h-7 rounded-md px-2 text-xs"
            >
              <.ui_icon name={:plus} class="size-3" />
              <span>New</span>
            </button>
          </div>

          <div class="px-2.5 pb-2.5">
            <form id="session-filter-form" phx-change="filter_sessions" role="search">
              <input
                type="search"
                name="query"
                value={@session_filter}
                placeholder="Filter sessions…"
                aria-label="Filter sessions"
                data-testid="session-filter-input"
                class="rex-filter w-full rounded-md px-2.5 py-1 text-base lg:text-xs"
              />
            </form>
          </div>

          <div
            id="workspace-session-list"
            data-preserve-scroll={@host_generation}
            phx-hook="SessionDragHook"
            data-host-generation={@host_generation}
            class="flex-1 overflow-y-auto px-2 pb-2 space-y-1"
          >
            <p :if={@visible_sessions == []} role="status" class="px-2 py-3 text-xs rex-text-muted">
              {cond do
                @connection_status != :connected -> "Connect to a Rex host to see its sessions."
                @sessions == [] -> "No Rex sessions yet."
                true -> "No matching sessions."
              end}
            </p>

            <div
              :for={session <- @visible_sessions}
              :key={session.id}
              id={"session-row-#{session.id}"}
              data-session-row={session.id}
              class={[
                "rex-session group relative flex min-w-0 items-stretch rounded-lg text-xs",
                if(@selected_session_id == session.id, do: "rex-session-selected")
              ]}
            >
              <button
                :if={
                  @renaming_session_id != session.id and @connection_status == :connected and
                    not @stale? and match?([_, _ | _], @visible_sessions)
                }
                type="button"
                data-session-drag-handle
                aria-label={"Reorder #{session.label}"}
                aria-keyshortcuts="ArrowUp ArrowDown"
                title="Drag or use the Up and Down arrow keys to reorder"
                class="rex-quiet-control inline-flex w-7 shrink-0 touch-none select-none items-center justify-center rounded-l-lg cursor-grab active:cursor-grabbing"
              >
                <.ui_icon name={:grip} class="size-3.5" />
              </button>
              <form
                :if={@renaming_session_id == session.id}
                phx-submit="submit_rename_session"
                data-escape-scope
                class="flex-1 min-w-0 flex items-center gap-1 px-2 py-1"
              >
                <input type="hidden" name="session_id" value={session.id} />
                <input
                  type="text"
                  name="label"
                  value={session.label}
                  autofocus
                  aria-label="Session name"
                  class="rex-filter w-full min-w-0 rounded px-1.5 py-0.5 text-base lg:text-xs"
                />
                <button
                  type="button"
                  phx-click="cancel_rename"
                  data-escape-dismiss
                  aria-label="Cancel rename"
                  class="rex-quiet-control inline-flex size-6 items-center justify-center rounded"
                >
                  <.ui_icon name={:close} class="size-3.5" />
                </button>
              </form>
              <button
                :if={@renaming_session_id != session.id}
                type="button"
                phx-click="select_session"
                phx-value-session_id={session.id}
                id={"session-item-#{session.id}"}
                data-testid={"session-item-#{session.id}"}
                aria-current={if @selected_session_id == session.id, do: "true"}
                class="flex-1 min-w-0 self-stretch flex items-center justify-between gap-1.5 pl-2.5 pr-14 lg:pr-2.5 lg:group-hover:pr-14 lg:group-focus-within:pr-14 py-2 text-left cursor-pointer lg:py-1.5"
                title={session.id}
              >
                <span class="truncate">{session.label}</span>
                <span class="flex shrink-0 items-center gap-1">
                  <.agent_status
                    state={Map.get(@session_statuses, session.id)}
                    test_id={"session-agent-status-#{session.id}"}
                  />
                  <span
                    :if={@selected_session_id == session.id && @view && length(@view.windows) > 1}
                    class="shrink-0 rounded px-1 py-0.25 text-[10px] font-mono opacity-75"
                  >
                    {length(@view.windows)}
                  </span>
                </span>
              </button>
              <div
                :if={@renaming_session_id != session.id}
                class="pointer-events-none absolute right-1 inset-y-0 z-10 flex items-center gap-0.5"
              >
                <button
                  type="button"
                  phx-click="start_rename_session"
                  phx-value-session_id={session.id}
                  title="Rename session"
                  aria-label="Rename session"
                  class="rex-quiet-control pointer-events-auto inline-flex size-6 shrink-0 items-center justify-center rounded cursor-pointer lg:opacity-0 lg:group-hover:opacity-100 lg:group-focus-within:opacity-100"
                >
                  <.ui_icon name={:edit} class="size-3" />
                </button>
                <button
                  type="button"
                  phx-click="destroy_session"
                  phx-value-session_id={session.id}
                  title="Destroy session"
                  aria-label="Destroy session"
                  class="rex-quiet-control pointer-events-auto inline-flex size-6 shrink-0 items-center justify-center rounded cursor-pointer hover:text-rose-300 lg:opacity-0 lg:group-hover:opacity-100 lg:group-focus-within:opacity-100"
                >
                  <.ui_icon name={:close} class="size-3.5" />
                </button>
              </div>
            </div>
          </div>

          <div class="rex-mobile-drawer-actions rex-safe-bottom lg:hidden grid grid-cols-2 gap-2 border-t p-3 text-xs">
            <button
              type="button"
              phx-click="open_panel"
              phx-value-panel="appearance"
              class="rex-control inline-flex items-center justify-center gap-1.5 min-h-10 rounded-md px-2"
            >
              <.ui_icon name={:theme} class="size-3.5" />
              <span>Theme</span>
            </button>
            <button
              type="button"
              phx-click="open_panel"
              phx-value-panel="activity"
              class="rex-control inline-flex items-center justify-center gap-1.5 min-h-10 rounded-md px-2"
            >
              <.ui_icon name={:server} class="size-3.5" />
              <span>Hosts</span>
            </button>
            <button
              type="button"
              phx-click="open_panel"
              phx-value-panel="forwards"
              class="rex-control inline-flex items-center justify-center gap-1.5 min-h-10 rounded-md px-2"
            >
              <.ui_icon name={:forwards} class="size-3.5" />
              <span>Forwards</span>
            </button>
            <button
              type="button"
              phx-click="refresh_workspace"
              class="rex-control inline-flex items-center justify-center gap-1.5 min-h-10 rounded-md px-2"
            >
              <.ui_icon name={:refresh} class="size-3.5" />
              <span>Refresh</span>
            </button>
          </div>
        </aside>

        <section class="rex-workspace-stage flex-1 flex flex-col min-w-0 min-h-0">
          <div
            :if={@view}
            id="workspace-tab-bar"
            phx-hook="TabDragHook"
            class="rex-tab-bar min-w-0 shrink-0 border-b px-2 flex items-center justify-between gap-2 text-xs"
          >
            <div
              id="workspace-tabs"
              data-preserve-scroll={@selected_session_id}
              class="flex min-w-0 flex-1 items-center gap-1 overflow-x-auto rex-no-scrollbar"
            >
              <div
                :for={win <- @view.windows}
                id={"workspace-tab-#{win.id}"}
                draggable="true"
                data-window-id={win.id}
                class={[
                  "rex-tab group flex h-7 items-stretch gap-0.5 rounded-md border pr-1 shrink-0 cursor-grab active:cursor-grabbing",
                  if(@active_window && @active_window.id == win.id, do: "rex-tab-selected")
                ]}
              >
                <form
                  :if={@renaming_window_id == win.id}
                  phx-submit="submit_rename_window"
                  data-escape-scope
                  class="flex items-center gap-1 pl-2"
                >
                  <input type="hidden" name="window_id" value={win.id} />
                  <input
                    type="text"
                    name="label"
                    value={win.label}
                    autofocus
                    class="rex-input w-28 rounded px-1.5 py-0.5 text-xs"
                  />
                  <button
                    type="button"
                    phx-click="cancel_rename"
                    data-escape-dismiss
                    aria-label="Cancel rename"
                    class="rex-quiet-control inline-flex size-5 items-center justify-center rounded"
                  >
                    <.ui_icon name={:close} class="size-3" />
                  </button>
                </form>
                <button
                  :if={@renaming_window_id != win.id}
                  type="button"
                  phx-click="select_window"
                  phx-value-window_id={win.id}
                  id={"window-tab-#{win.id}"}
                  data-testid={"window-tab-#{win.id}"}
                  aria-current={if @active_window && @active_window.id == win.id, do: "true"}
                  class="self-stretch flex items-center max-w-40 truncate pl-2 pr-1 text-left font-medium cursor-pointer"
                >
                  {win.label}
                </button>
                <span class="flex items-center">
                  <.agent_status
                    state={
                      ProgramStatus.highest(Enum.map(win.terminal_ids, &Map.get(@pane_statuses, &1)))
                    }
                    test_id={"tab-agent-status-#{win.id}"}
                  />
                </span>
                <button
                  :if={@renaming_window_id != win.id}
                  type="button"
                  phx-click="start_rename_window"
                  phx-value-window_id={win.id}
                  title="Rename tab"
                  aria-label="Rename tab"
                  class="rex-quiet-control self-center inline-flex size-5 items-center justify-center rounded cursor-pointer lg:opacity-0 lg:group-hover:opacity-100 lg:group-focus-within:opacity-100"
                >
                  <.ui_icon name={:edit} class="size-3" />
                </button>
                <button
                  type="button"
                  phx-click="close_window"
                  phx-value-window_id={win.id}
                  title="Close tab"
                  aria-label="Close tab"
                  class="rex-quiet-control self-center inline-flex size-5 items-center justify-center rounded cursor-pointer hover:text-rose-300"
                >
                  <.ui_icon name={:close} class="size-3" />
                </button>
              </div>

              <button
                type="button"
                phx-click="create_window"
                data-testid="new-window-btn"
                title="New tab"
                class="rex-quiet-control inline-flex items-center gap-1 min-h-7 shrink-0 rounded-md px-2"
              >
                <.ui_icon name={:plus} class="size-3" />
                <span>Tab</span>
              </button>
            </div>

            <button
              :if={@zen_mode}
              type="button"
              phx-click="toggle_zen_mode"
              data-testid="exit-zen-btn"
              title="Exit Zen Focus Mode"
              class="rex-control inline-flex shrink-0 items-center gap-1 rounded-md px-2 py-1 text-[11px]"
            >
              <.ui_icon name={:zen_exit} class="size-3" />
              <span>Exit Zen</span>
            </button>
          </div>

          <button
            :if={@zen_mode && is_nil(@view)}
            type="button"
            phx-click="toggle_zen_mode"
            data-testid="exit-zen-btn"
            class="rex-control fixed top-3 right-3 z-40 inline-flex items-center gap-1.5 rounded-md px-2.5 py-1.5 text-xs shadow-lg"
          >
            <.ui_icon name={:zen_exit} class="size-3.5" />
            <span>Exit Zen</span>
          </button>

          <div
            :if={@active_window && length(@active_window.terminal_ids) > 1}
            data-testid="mobile-pane-switcher"
            class="rex-pane-switcher lg:hidden shrink-0 border-b px-2 py-1 flex items-center gap-2 text-xs"
          >
            <div
              id="mobile-pane-list"
              data-preserve-scroll={@active_window.id}
              class="rex-no-scrollbar flex flex-1 items-center gap-1 overflow-x-auto min-w-0"
            >
              <button
                :for={{bid, idx} <- Enum.with_index(@active_window.terminal_ids, 1)}
                id={"mobile-pane-#{bid}"}
                type="button"
                phx-click="focus_block"
                phx-value-block_id={bid}
                data-testid={"mobile-pane-pill-#{bid}"}
                aria-pressed={to_string(@active_window.focused_block_id == bid)}
                class={[
                  "flex min-h-8 shrink-0 items-center gap-1.5 rounded-md border px-2.5 font-medium transition-colors",
                  if(@active_window.focused_block_id == bid,
                    do: "rex-tab-selected",
                    else: "rex-control"
                  )
                ]}
              >
                Pane {idx}
                <.agent_status
                  state={Map.get(@pane_statuses, bid)}
                  test_id={"mobile-agent-status-#{bid}"}
                />
              </button>
            </div>
            <button
              type="button"
              phx-click="toggle_mobile_tiled_view"
              data-testid="mobile-layout-toggle"
              aria-pressed={to_string(@mobile_tiled_view)}
              class="rex-control min-h-8 shrink-0 rounded px-2"
            >
              Tiled view
            </button>
          </div>

          <div
            :if={@active_window && @active_window.floating_layer_count > 0}
            class="rex-pane-header shrink-0 border-b px-3 py-1.5 text-[11px] rex-text-muted flex items-center gap-2 flex-wrap"
            data-testid="floating-layers-bar"
          >
            <span>{@active_window.floating_layer_count} floating layer(s)</span>
            <button
              :for={layer <- @active_window.floating_layers}
              :if={layer.state == "minimized"}
              type="button"
              phx-click="layer_restore"
              phx-value-layer_id={layer.id}
              data-testid={"restore-layer-#{layer.id}"}
              class="rex-control rounded-md px-2 py-0.5 text-[10px] cursor-pointer"
            >
              Restore {layer.id}
            </button>
          </div>

          <div class="relative flex-1 flex min-w-0 min-h-0 lg:p-1.5">
            <div
              :if={is_nil(@view)}
              class="flex flex-1 flex-col items-center justify-center overflow-y-auto p-5 text-center sm:p-8"
            >
              <img
                src={~p"/images/rexweb-192.png"}
                alt=""
                width="52"
                height="52"
                class="mb-4 rounded-2xl ring-1 ring-white/10 shadow-sm"
              />
              <%= if @connection_status == :connected do %>
                <h2 class="text-base font-semibold tracking-tight">No session selected</h2>
                <p class="mb-5 mt-1 text-sm rex-text-muted">
                  Select a Rex session or start a new one.
                </p>
                <button
                  type="button"
                  phx-click="create_session"
                  data-testid="empty-new-session-btn"
                  class="rex-primary min-h-10 rounded-xl px-4 text-sm cursor-pointer"
                >
                  Create session
                </button>
              <% else %>
                <h2 class="text-base font-semibold tracking-tight">Connect to a Rex host</h2>
                <p class="mb-5 mt-1 text-sm rex-text-muted">
                  Add or select a host to open its sessions.
                </p>
                <button
                  type="button"
                  phx-click="open_panel"
                  phx-value-panel="activity"
                  data-testid="empty-open-hosts-btn"
                  class="rex-primary min-h-10 rounded-xl px-4 text-sm cursor-pointer"
                >
                  Open hosts
                </button>
              <% end %>
            </div>

            <.layout_node
              :if={@view && @active_window}
              node={@active_window.tree}
              host_id={@selected_host_id}
              session_id={@selected_session_id}
              focused_block_id={@active_window.focused_block_id}
              program_statuses={@pane_statuses}
              search_block_id={@search_block_id}
              search_query={@search_query}
              mobile_focus_only={not @mobile_tiled_view}
            />

            <div
              :for={
                {layer, z_idx} <-
                  ((@active_window && @active_window.floating_layers) || [])
                  |> Enum.with_index()
                  |> Enum.filter(fn {l, _} -> l.state != "minimized" end)
              }
              id={"floating-layer-#{layer.id}"}
              data-testid={"floating-layer-#{layer.id}"}
              phx-hook="FloatingLayerHook"
              data-layer-id={layer.id}
              data-bounds={layer.bounds |> Tuple.to_list() |> Enum.join(",")}
              style={floating_layer_style(layer.bounds, z_idx)}
              class="rex-panel absolute rounded-xl border border-[var(--rex-pane-focus-border)] flex flex-col overflow-hidden"
            >
              <div class="rex-pane-header h-7 shrink-0 border-b px-2 flex items-center justify-between text-[10px]">
                <button
                  type="button"
                  data-layer-drag-handle
                  aria-label="Move floating layer with the arrow keys"
                  title="Drag to move, or use the arrow keys"
                  class="rex-quiet-control touch-none select-none cursor-grab active:cursor-grabbing flex-1 min-w-0 h-full truncate text-left font-mono"
                >
                  Floating · {layer.id}
                </button>
                <div class="flex items-center gap-0.5">
                  <button
                    type="button"
                    phx-click="layer_raise"
                    phx-value-layer_id={layer.id}
                    title="Raise floating layer"
                    aria-label="Raise floating layer"
                    class="rex-quiet-control inline-flex size-5 items-center justify-center rounded"
                  >
                    <.ui_icon name={:arrow_up} class="size-3" />
                  </button>
                  <button
                    type="button"
                    phx-click="layer_minimize"
                    phx-value-layer_id={layer.id}
                    title="Minimize floating layer"
                    aria-label="Minimize floating layer"
                    class="rex-quiet-control inline-flex size-5 items-center justify-center rounded"
                  >
                    <.ui_icon name={:minimize} class="size-3" />
                  </button>
                  <button
                    type="button"
                    phx-click="layer_close"
                    phx-value-layer_id={layer.id}
                    title="Close floating layer"
                    aria-label="Close floating layer"
                    class="rex-quiet-control inline-flex size-5 items-center justify-center rounded hover:text-rose-300"
                  >
                    <.ui_icon name={:close} class="size-3" />
                  </button>
                </div>
              </div>
              <div class="flex-1 flex min-w-0 min-h-0">
                <.layout_node
                  node={layer.tree}
                  dockable={true}
                  dock_in_new_tab={is_nil(@active_window.tree)}
                  host_id={@selected_host_id}
                  session_id={@selected_session_id}
                  focused_block_id={@active_window.focused_block_id}
                  program_statuses={@pane_statuses}
                  search_block_id={@search_block_id}
                  search_query={@search_query}
                />
              </div>
            </div>
          </div>

          <.mobile_toolbar :if={@active_window} />

          <footer
            :if={not @zen_mode}
            class="rex-status-bar hidden h-7 shrink-0 items-center justify-between gap-3 border-t px-3 text-[11px] rex-text-muted lg:flex"
          >
            <div class="flex min-w-0 items-center gap-2.5">
              <span data-testid="connection-status" class="flex shrink-0 items-center gap-1.5">
                <span
                  aria-hidden="true"
                  class={[
                    "rex-status-dot",
                    cond do
                      @connection_status == :connected -> "rex-status-online"
                      @connection_status == :connecting -> "rex-status-connecting"
                      true -> nil
                    end
                  ]}
                />
                {if @connection_status == :connected, do: "Rex Connected", else: "Disconnected"}
              </span>
              <span :if={@selected_host} class="truncate border-l rex-border pl-2.5">
                {@selected_host.name}
              </span>
              <span :if={@active_window} class="shrink-0 border-l rex-border pl-2.5 font-mono">
                {length(@active_window.terminal_ids)}
                {if length(@active_window.terminal_ids) == 1, do: "pane", else: "panes"}
              </span>
            </div>

            <div class="flex items-center gap-2 shrink-0">
              <div
                id="rexweb-prefs-bar"
                phx-hook="PreferencesHook"
                phx-update="ignore"
                class="flex items-center gap-1"
              >
                <button
                  type="button"
                  data-pref-action="font-dec"
                  title="Decrease terminal font size"
                  class="rex-quiet-control h-5 rounded px-1.5 font-mono text-[10px]"
                >
                  A-
                </button>
                <span data-pref-size-label class="text-[10px] font-mono w-7 text-center">
                  14px
                </span>
                <button
                  type="button"
                  data-pref-action="font-inc"
                  title="Increase terminal font size"
                  class="rex-quiet-control h-5 rounded px-1.5 font-mono text-[10px]"
                >
                  A+
                </button>
                <button
                  type="button"
                  data-pref-action="toggle-theme"
                  title="Toggle terminal dark/light theme"
                  class="rex-quiet-control ml-1 h-5 rounded px-1.5 text-[10px]"
                >
                  <span data-pref-theme-label>Dark</span>
                </button>
              </div>
              <button
                type="button"
                phx-click="refresh_workspace"
                title="Refresh workspace"
                class="rex-quiet-control inline-flex items-center gap-1 border-l rex-border pl-2 h-5 rounded px-1.5 text-[10px]"
              >
                <.ui_icon name={:refresh} class="size-3" />
                <span>Refresh</span>
              </button>
            </div>
          </footer>
        </section>
      </div>
      <div
        :if={@keymap_open}
        id="workspace-keymap-dialog"
        tabindex="-1"
        data-dismiss-event="close_keymap"
        role="dialog"
        aria-modal="true"
        aria-label="Keyboard Shortcuts"
        data-testid="keymap-dialog"
        class="rex-backdrop fixed inset-0 z-50 backdrop-blur-sm flex items-center justify-center p-4"
      >
        <div class="rex-panel w-full max-w-2xl max-h-[80vh] rounded-2xl border flex flex-col overflow-hidden text-xs">
          <div class="rex-panel-header px-5 py-3.5 border-b flex items-center justify-between">
            <div>
              <h2 class="text-sm font-semibold">Keyboard Shortcuts &amp; Modes</h2>
              <p class="text-[11px] rex-text-muted">
                Browser-safe defaults. Prefix sequence:
                <kbd class="rex-kbd rounded px-1 py-0.5 font-mono text-[10px]">Ctrl+Shift+X</kbd>
                (2s timeout, Esc cancels).
              </p>
            </div>
            <button
              type="button"
              phx-click="close_keymap"
              data-overlay-focus
              class="rex-control min-h-7 rounded-lg px-2.5 cursor-pointer"
            >
              Close
            </button>
          </div>
          <div class="rex-panel-footer px-5 py-3 border-b space-y-2">
            <div
              :if={@keymap_error}
              role="alert"
              class="rex-alert-error rounded-lg px-2.5 py-1.5"
            >
              {@keymap_error}
            </div>
            <div
              :if={@keymap_notice}
              role="status"
              class="rex-alert-notice rounded-lg px-2.5 py-1.5"
            >
              {@keymap_notice}
            </div>
            <form phx-submit="save_keymap_override" class="flex flex-wrap items-center gap-2">
              <select
                name="action_id"
                id="keymap-action-select"
                data-preserve-choice
                data-testid="keymap-action-select"
                class="rex-input flex-1 min-w-[160px] rounded-md px-2 py-1 font-mono"
              >
                <option
                  :for={b <- Keymap.defaults() |> Enum.uniq_by(& &1.action_id)}
                  value={b.action_id}
                >
                  {b.action_id}
                </option>
              </select>
              <input
                type="text"
                name="combo"
                placeholder="e.g. Alt+Shift+U"
                required
                data-testid="keymap-combo-input"
                class="rex-input w-40 rounded-md px-2 py-1 font-mono"
              />
              <button
                type="submit"
                data-testid="keymap-save-btn"
                class="rex-primary rounded-md px-2.5 py-1"
              >
                Bind
              </button>
              <button
                type="button"
                phx-click="reset_keymap_overrides"
                data-testid="keymap-reset-btn"
                class="rex-control rounded-md px-2.5 py-1"
              >
                Reset
              </button>
            </form>
          </div>
          <div id="keymap-bindings" data-preserve-scroll class="flex-1 overflow-y-auto p-4 space-y-2">
            <div
              :for={b <- Keymap.defaults()}
              class="flex items-center justify-between border-b rex-border pb-1.5"
            >
              <span class="font-mono">{b.action_id}</span>
              <span class="flex items-center gap-2">
                <span
                  :if={is_nil(b.prefix) && Map.has_key?(@keymap_overrides, b.action_id)}
                  class="rex-badge-accent rounded px-1.5 py-0.5 text-[10px] font-mono"
                >
                  {@keymap_overrides[b.action_id]}
                </span>
                <span class="text-[10px] uppercase rex-text-muted">{b.context}</span>
                <kbd class="rex-kbd rounded px-1.5 py-0.5 font-mono text-[11px]">
                  {if b.prefix, do: "#{b.prefix} → #{b.combo}", else: b.combo}
                </kbd>
              </span>
            </div>
          </div>
        </div>
      </div>

      <.appearance_modal
        open={@active_panel == :appearance}
        ghostty_import_error={@ghostty_import_error}
        ghostty_import_notice={@ghostty_import_notice}
      />

      <.custom_scripts_modal
        open={@active_panel == :custom_scripts}
        scripts={@streams.custom_scripts}
        harnesses={@script_harnesses}
        harnesses_list={@streams.script_harnesses_list}
        mode={@script_mode}
        selection={@script_selection}
        form={@script_form}
        error={@panel_error}
        sessions={@sessions}
        host={@selected_host}
        ready={@connection_status == :connected and not @stale?}
      />

      <.activity_and_hosts_drawer
        open={@active_panel == :activity}
        hosts={@hosts}
        selected_host_id={@selected_host_id}
        activity_entries={filtered_activity(@activity_index, @activity_filter)}
        activity_counts={@activity_counts}
        activity_filter={@activity_filter}
        host_form_open={@host_form_open}
        host_form_editing_id={@host_form_editing_id}
        host_form_kind={@host_form_kind}
        host_form={@host_form}
        host_test_results={@host_test_results}
        ssh_statuses={@ssh_statuses}
        panel_error={@panel_error}
        panel_notice={@panel_notice}
        server_version={@server_version}
      />

      <.forwards_and_transfers_modal
        open={@active_panel == :forwards}
        forwards={@forwards}
        detected_ports={@detected_ports}
        transfers={@transfers}
        selected_session_id={@selected_session_id}
        focused_block_id={
          case @active_window do
            %{focused_block_id: id} when is_binary(id) -> id
            %{terminal_ids: [first | _]} -> first
            _ -> nil
          end
        }
        panel_error={@panel_error}
        panel_notice={@panel_notice}
      />

      <.command_palette
        open={@palette_open}
        query={@palette_query}
        entries={@palette_entries}
        selected_id={@palette_selection && @palette_selection.id}
        pending_confirm={@pending_confirm}
        pending_input={@pending_input}
      />
    </div>
    """
  end

  defp workspace_overlay(%{pending_confirm: confirm}) when not is_nil(confirm),
    do: "action-confirm-dialog"

  defp workspace_overlay(%{palette_open: true}), do: "command-palette-dialog"
  defp workspace_overlay(%{active_panel: :forwards}), do: "forwards-transfers-modal"
  defp workspace_overlay(%{active_panel: :activity}), do: "activity-hosts-drawer"
  defp workspace_overlay(%{active_panel: :appearance}), do: "appearance-settings-modal"
  defp workspace_overlay(%{active_panel: :custom_scripts}), do: "custom-scripts-modal"
  defp workspace_overlay(%{keymap_open: true}), do: "workspace-keymap-dialog"
  defp workspace_overlay(%{mobile_nav_open: true}), do: "workspace-sessions"
  defp workspace_overlay(_), do: nil

  defp open_palette(socket) do
    socket
    |> assign(:palette_open, true)
    |> assign(:palette_query, "")
    |> assign(:pending_input, nil)
    |> assign(:pending_confirm, nil)
    |> then(fn socket ->
      selected = selected_palette_entry(palette_entries(socket), nil)
      assign(socket, :palette_selected_id, selected && selected.id)
    end)
  end

  defp close_palette(socket) do
    socket
    |> maybe_close_palette(true)
    |> assign(:pending_confirm, nil)
  end

  defp trigger_palette_action(socket, action) do
    ctx = Context.from_assigns(socket.assigns)

    case action.availability.(ctx) do
      {:unavailable, reason} ->
        assign(socket, :error_banner, "Action unavailable: #{reason}")

      :available ->
        if is_map(action.input_prompt) do
          assign(socket, :pending_input, %{action: action})
        else
          run_action(socket, action.id, %{}, close_palette?: true)
        end
    end
  end

  defp run_action(socket, action_id, args, opts) do
    close_palette? = Keyword.get(opts, :close_palette?, false)
    restore_focus? = Keyword.get(opts, :restore_focus?, close_palette?)
    server_confirmed? = Keyword.get(opts, :confirmed?, false)
    ctx = Context.from_assigns(socket.assigns)

    case Dispatcher.dispatch(action_id, args, ctx, socket.assigns.controller,
           confirmed: server_confirmed?
         ) do
      {:ok, result} ->
        socket =
          socket
          |> assign(:error_banner, nil)
          |> assign(
            :recent_actions,
            Dispatcher.record_recent(socket.assigns.recent_actions, action_id)
          )
          |> maybe_close_palette(close_palette?)
          |> apply_ui_effect(Map.get(result, :ui_effect))

        if restore_focus? and is_nil(Map.get(result, :ui_effect)) do
          restore_terminal_focus(socket, Map.get(result, :focus_block_id))
        else
          socket
        end

      {:confirm, action, validated_args} ->
        socket
        |> assign(:palette_open, false)
        |> assign(:pending_input, nil)
        |> assign(:pending_confirm, %{
          action: action,
          args: validated_args,
          host_id: socket.assigns.selected_host_id,
          session_id: socket.assigns.selected_session_id,
          host_generation: Map.get(socket.assigns, :host_generation, 0)
        })

      {:error, _code, message} ->
        socket
        |> maybe_close_palette(close_palette?)
        |> assign(:error_banner, message)
    end
  end

  defp maybe_close_palette(socket, true) do
    socket
    |> assign(:palette_open, false)
    |> assign(:palette_query, "")
    |> assign(:palette_selected_id, nil)
    |> assign(:pending_input, nil)
  end

  defp maybe_close_palette(socket, false), do: socket

  defp apply_ui_effect(socket, nil), do: socket

  defp apply_ui_effect(socket, {:prefs, action}) do
    push_event(socket, "prefs:action", %{action: action})
  end

  defp apply_ui_effect(socket, {:resnapshot, block_id}) do
    push_event(socket, "terminal:resnapshot", %{block_id: block_id})
  end

  defp apply_ui_effect(socket, {:takeover, block_id}) do
    push_event(socket, "terminal:takeover", %{block_id: block_id})
  end

  defp apply_ui_effect(socket, {:toggle_copy_mode, block_id}) do
    push_event(socket, "terminal:copy_mode", %{block_id: block_id})
  end

  defp apply_ui_effect(socket, :focus_workspace_controls) do
    push_event(socket, "workspace:focus_control", %{id: "workspace-palette-button"})
  end

  defp apply_ui_effect(socket, :toggle_keymap) do
    assign(socket, :keymap_open, not socket.assigns.keymap_open)
  end

  defp apply_ui_effect(socket, :palette_toggle) do
    if socket.assigns.palette_open or not is_nil(socket.assigns.pending_confirm) do
      close_palette(socket)
    else
      open_palette(socket)
    end
  end

  defp apply_ui_effect(socket, {:open_panel, panel}) do
    open_panel(socket, panel)
  end

  defp apply_ui_effect(socket, :toggle_sidebar) do
    assign(socket, :sidebar_collapsed, not socket.assigns.sidebar_collapsed)
  end

  defp apply_ui_effect(socket, :toggle_zen) do
    assign(socket, :zen_mode, not socket.assigns.zen_mode)
  end

  defp apply_ui_effect(socket, {:toggle_search, block_id}) do
    if socket.assigns.search_block_id == block_id do
      socket
      |> assign(:search_block_id, nil)
      |> assign(:search_query, "")
      |> push_event("terminal:search", %{block_id: block_id, action: "clear"})
      |> restore_terminal_focus(block_id)
    else
      socket
      |> assign(:search_block_id, block_id)
      |> assign(:search_query, "")
    end
  end

  defp open_panel(socket, panel) do
    socket =
      socket
      |> assign(:mobile_nav_open, false)
      |> assign(:active_panel, panel)
      |> assign(:panel_error, nil)
      |> assign(:panel_notice, nil)
      |> assign(:ghostty_import_error, nil)
      |> assign(:ghostty_import_notice, nil)
      |> assign(:host_form_open, false)
      |> assign(:host_form_editing_id, nil)
      |> assign(:host_form_kind, "ssh")
      |> assign(:host_form, blank_host_form())
      |> assign(:host_test_results, %{})
      |> assign(:ssh_statuses, %{})

    case panel do
      :custom_scripts ->
        script_list(socket)

      :activity ->
        socket
        |> assign(:hosts, HostRegistry.list_public())
        |> assign(:ssh_statuses, safe_ssh_statuses())

      :forwards ->
        detected =
          with ctrl when is_pid(ctrl) <- socket.assigns.controller,
               %{focused_block_id: bid} when is_binary(bid) <- socket.assigns.active_window,
               {:ok, ports} <- WorkspaceController.terminal_ports(ctrl, bid) do
            ports
          else
            _ -> []
          end

        socket
        |> assign(:forwards, ForwardManager.list_forwards(socket.assigns.session_token || ""))
        |> assign(:detected_ports, detected)
        |> assign(:transfers, TransferManager.list_transfers(socket.assigns.session_token || ""))

      _ ->
        socket
    end
  end

  defp script_list(socket, error \\ nil) do
    harnesses = CustomScripts.harnesses()

    socket
    |> assign(
      script_selection: nil,
      script_form: nil,
      script_mode: nil,
      panel_error: error,
      script_harnesses: harnesses
    )
    |> stream(:custom_scripts, CustomScripts.list(), reset: true)
    |> stream(:script_harnesses_list, harnesses, reset: true)
  end

  defp open_script_form(socket, mode, selection, params) do
    assign(socket,
      script_selection: selection,
      script_form: to_form(params, as: :script),
      script_mode: mode,
      panel_error: nil
    )
  end

  defp script_form_error(socket, params, reason) do
    fields = Map.merge(socket.assigns.script_form.params, script_form_fields(params))
    assign(socket, script_form: to_form(fields, as: :script), panel_error: script_error(reason))
  end

  defp script_form_fields(params) do
    fields =
      params
      |> Map.take([
        "title",
        "script_prompt",
        "destination",
        "cwd",
        "harness_id",
        "cli_flags",
        "name",
        "command"
      ])
      |> Map.filter(fn {_key, value} -> is_binary(value) end)

    case Map.fetch(params, "script_messages") do
      {:ok, messages} ->
        Map.put(fields, "script_messages", CustomScripts.draft_messages(messages))

      :error ->
        fields
    end
  end

  defp script_default_harness(script, harnesses) do
    id = script["harness_id"]
    if Enum.any?(harnesses, &(&1["id"] == id)), do: id, else: ""
  end

  defp current_script_harness(nil, _), do: {:error, :harness_changed}

  defp current_script_harness(harness, viewed_harnesses) do
    if harness in viewed_harnesses, do: {:ok, harness}, else: {:error, :harness_changed}
  end

  defp script_destination("", _sessions), do: {:ok, :new}

  defp script_destination(id, sessions) when is_binary(id) do
    if Enum.any?(sessions, &(&1.id == id)), do: {:ok, id}, else: {:error, :session_unavailable}
  end

  defp script_destination(_, _), do: {:error, :session_unavailable}

  defp script_cwd(cwd) when cwd in [nil, ""], do: {:ok, []}

  defp script_cwd("/" <> _ = cwd) when byte_size(cwd) <= 4096 do
    if String.valid?(cwd) and not String.contains?(cwd, "\0"),
      do: {:ok, [cwd: cwd]},
      else: {:error, :invalid_cwd}
  end

  defp script_cwd(_), do: {:error, :invalid_cwd}

  defp script_error(:invalid_script_title),
    do: "Enter a one-line name up to #{CustomScripts.max_title()} bytes."

  defp script_error(:invalid_script_prompt),
    do: "Enter a prompt up to #{CustomScripts.max_prompt()} bytes."

  defp script_error(:invalid_run_prompt),
    do:
      "The saved prompt and additional messages must fit within #{CustomScripts.max_prompt()} bytes."

  defp script_error(:invalid_startup_options),
    do: "Enter valid CLI flags with balanced quotes and at most one {prompt} placeholder."

  defp script_error(:invalid_harness_name), do: "Enter a one-line name for the coding harness."

  defp script_error(:invalid_harness_command),
    do: "Enter one executable name or path. Put its arguments in CLI flags."

  defp script_error(:harness_changed),
    do: "The coding harness changed or is unavailable. Check your selection."

  defp script_error(:script_changed),
    do: "This script changed in another tab. Reopen it before trying again."

  defp script_error(:unknown_harness), do: "Choose a saved coding harness."
  defp script_error(:invalid_cwd), do: "Enter an absolute directory on the selected Rex host."
  defp script_error(:session_unavailable), do: "Choose an available session or create a new one."
  defp script_error(:not_connected), do: "Connect to a Rex host to run a script."

  defp script_error(:outcome_unknown),
    do: "Rex did not confirm the launch. Check the destination before trying again."

  defp script_error(:launch_failed),
    do:
      "Rex could not launch the harness. Check the working directory and the harness installation on this host."

  defp script_error(_), do: "Could not save the script."

  defp reconcile_pane_statuses(
         %{
           controller: ctrl,
           connection_status: :connected,
           selected_host_id: host,
           host_generation: generation,
           selected_session_id: session,
           program_statuses: current,
           activity_index: previous,
           view: %{windows: windows}
         },
         reducer
       )
       when is_pid(ctrl) and is_binary(session) do
    polled = activity_pane_statuses(reducer, host, session)
    poll = Map.get(reducer.complete_polls, host)
    complete_poll? = not is_nil(poll) and poll != Map.get(previous.complete_polls, host)

    block_ids =
      windows
      |> Enum.flat_map(& &1.terminal_ids)
      |> Enum.uniq()
      |> Enum.filter(fn block_id ->
        (complete_poll? or Map.has_key?(polled, block_id)) and
          Map.get(polled, block_id) != Map.get(current, block_id)
      end)

    if block_ids != [] do
      WorkspaceController.refresh_program_statuses(ctrl, {host, generation, session}, block_ids)
    end
  end

  defp reconcile_pane_statuses(_, _), do: :ok

  defp activity_pane_statuses(index, host, session) do
    index.entries
    |> Map.values()
    |> Enum.filter(&(&1.host_id == host and &1.session_id == session and not &1.stale?))
    |> Enum.group_by(& &1.block_id, &{ProgramStatus.from_string(&1.state), &1.reported_at})
    |> Map.new(fn {block, reports} -> {block, ProgramStatus.latest(reports)} end)
  end

  defp filtered_activity(index, "all"), do: ActivityReducer.list(index)
  defp filtered_activity(index, "working"), do: ActivityReducer.list(index, group: :working)
  defp filtered_activity(index, "attention"), do: ActivityReducer.list(index, group: :attention)
  defp filtered_activity(index, "finished"), do: ActivityReducer.list(index, group: :finished)
  defp filtered_activity(index, _), do: ActivityReducer.list(index)

  defp restore_terminal_focus(socket, explicit_block_id) do
    target =
      explicit_block_id ||
        case socket.assigns.active_window do
          %{focused_block_id: id} when is_binary(id) -> id
          %{terminal_ids: [first | _]} -> first
          _ -> nil
        end

    if is_binary(target) do
      push_event(socket, "terminal:focus", %{block_id: target})
    else
      socket
    end
  end

  defp palette_entries(%Phoenix.LiveView.Socket{assigns: assigns}), do: palette_entries(assigns)

  defp palette_entries(assigns) when is_map(assigns) do
    ctx = Context.from_assigns(assigns)
    Registry.list_for_palette(ctx, assigns.palette_query, assigns.recent_actions)
  end

  defp change_palette_query(socket, query)
       when is_binary(query) and query != socket.assigns.palette_query do
    socket = assign(socket, :palette_query, query)
    selected = selected_palette_entry(palette_entries(socket), socket.assigns.palette_selected_id)

    socket
    |> assign(:palette_selected_id, selected && selected.id)
    |> push_event("palette:reveal", %{})
  end

  defp change_palette_query(socket, _query), do: socket

  defp selected_palette_entry(entries, selected_id) do
    Enum.find(entries, &(&1.id == selected_id)) ||
      Enum.find(entries, & &1.available?) || List.first(entries)
  end

  defp floating_layer_style({x, y, w, h}, z_idx) do
    "left: #{Float.round(x * 100.0, 2)}%; top: #{Float.round(y * 100.0, 2)}%; width: #{Float.round(w * 100.0, 2)}%; height: #{Float.round(h * 100.0, 2)}%; z-index: #{20 + z_idx};"
  end

  defp filter_sessions(sessions, query) when is_binary(query) do
    q = query |> String.trim() |> String.downcase()

    if q == "" do
      sessions
    else
      Enum.filter(sessions, fn s ->
        String.contains?(String.downcase(s.label || ""), q) or
          String.contains?(String.downcase(s.id || ""), q)
      end)
    end
  end

  defp filter_sessions(sessions, _), do: sessions

  defp merge_selected_session_status(session_statuses, sid, view, false, pane_statuses)
       when is_binary(sid) and not is_nil(view) do
    case ProgramStatus.highest(Map.values(pane_statuses)) do
      nil -> Map.delete(session_statuses, sid)
      state -> Map.put(session_statuses, sid, state)
    end
  end

  defp merge_selected_session_status(session_statuses, _sid, _view, _stale?, _pane_statuses),
    do: session_statuses

  defp switch_controller_host(socket, host_id, target_session_id, pending_focus) do
    next_gen =
      if ctrl = socket.assigns.controller do
        case WorkspaceController.select_host(ctrl, host_id, target_session_id) do
          {:ok, gen} when is_integer(gen) -> gen
          _ -> socket.assigns.host_generation + 1
        end
      else
        socket.assigns.host_generation + 1
      end

    socket
    |> assign(:selected_host_id, host_id)
    |> assign(:host_generation, next_gen)
    |> assign(:host_revision, nil)
    |> assign(:selected_session_id, target_session_id)
    |> assign(:sessions, [])
    |> assign(:view, nil)
    |> assign(:active_window, nil)
    |> assign(:connection_status, :connecting)
    |> assign(:pending_confirm, nil)
    |> assign(:pending_focus_block, pending_focus)
  end

  defp maybe_complete_pending_focus(
         %{assigns: %{pending_focus_block: %{host_id: hid, session_id: sid} = dest}} = socket,
         ws_state
       ) do
    incoming_host = Map.get(ws_state, :host_id, socket.assigns.selected_host_id)
    wid = Map.get(dest, :window_id)
    bid = Map.get(dest, :block_id)

    cond do
      incoming_host != hid ->
        assign(socket, :pending_focus_block, nil)

      ws_state.connection_status == :disconnected ->
        socket
        |> assign(:pending_focus_block, nil)
        |> assign(
          :error_banner,
          "Cannot navigate: failed to connect to host '#{hid}'"
        )

      ws_state.connection_status == :connected and not ws_state.stale? ->
        apply_pending_destination(socket, ws_state, hid, sid, wid, bid)

      true ->
        socket
    end
  end

  defp maybe_complete_pending_focus(socket, _ws_state), do: socket

  defp apply_pending_destination(socket, ws_state, hid, sid, wid, bid) do
    ctrl = socket.assigns.controller
    view = ws_state.view

    cond do
      ws_state.selected_session_id != sid or is_nil(view) ->
        socket
        |> assign(:pending_focus_block, nil)
        |> assign(
          :error_banner,
          "Target session '#{sid}' is no longer available on host '#{hid}'"
        )

      is_binary(wid) and not Enum.any?(view.windows, &(&1.id == wid)) ->
        socket
        |> assign(:pending_focus_block, nil)
        |> assign(
          :error_banner,
          "Target window '#{wid}' is no longer available on host '#{hid}'"
        )

      is_binary(bid) and not Enum.any?(view.windows, &Map.has_key?(&1.blocks, bid)) ->
        socket
        |> assign(:pending_focus_block, nil)
        |> assign(
          :error_banner,
          "Target pane '#{bid}' is no longer available on host '#{hid}'"
        )

      true ->
        if is_binary(wid) and ctrl do
          _ = WorkspaceController.focus_window(ctrl, wid)
        end

        if is_binary(bid) and ctrl do
          _ = WorkspaceController.focus_block(ctrl, bid)
        end

        socket
        |> assign(:pending_focus_block, nil)
        |> then(fn s ->
          if is_binary(bid), do: restore_terminal_focus(s, bid), else: s
        end)
    end
  end

  defp blank_host_form(kind \\ "ssh") do
    to_form(
      %{
        "id" => "",
        "name" => "",
        "kind" => kind,
        "socket_path" => "",
        "expected_host_id" => "",
        "ssh_host" => "",
        "ssh_user" => "",
        "ssh_port" => "22",
        "remote_socket_path" => "",
        "identity_file" => "",
        "known_hosts_path" => "",
        "use_ssh_agent" => "false"
      },
      as: :host
    )
  end

  defp keep_existing_if_blank(val, existing) when is_binary(val) do
    if String.trim(val) == "", do: existing, else: String.trim(val)
  end

  defp keep_existing_if_blank(_, existing), do: existing

  defp safe_ssh_statuses do
    if Process.whereis(SSHManager) do
      SSHManager.all_statuses()
    else
      %{}
    end
  end

  defp format_host_error(:private_key_not_allowed_in_profile),
    do:
      "Private keys, passphrases, and passwords cannot be stored in host profiles; mount a read-only key file instead."

  defp format_host_error(:cannot_remove_default_host),
    do: "Cannot remove the current default host. Set another host as default first."

  defp format_host_error(:host_reconfigured),
    do: "This profile changed. Test the connection again before approving trust."

  defp format_host_error(:ssh_command_timeout),
    do: "SSH discovery or host-key scanning exceeded its time limit."

  defp format_host_error(:host_key_untrusted),
    do: "SSH host key is not trusted yet. Click Test to inspect and approve the host fingerprint."

  defp format_host_error({:host_key_changed, %{actual: %{fingerprint: fp}}}),
    do:
      "SECURITY WARNING: SSH host key CHANGED (observed #{fp}). Connection refused. Verify the server before using Reset Trust."

  defp format_host_error(:rex_host_identity_unpinned),
    do:
      "Rex server identity is not pinned yet. Click Test Connection and pin the observed Rex Host ID."

  defp format_host_error(:local_socket_bind_failed),
    do:
      "SSH connected, but could not create the local tunnel socket. Check permissions and UID/GID ownership of /run/rexweb (e.g. uid=10001,gid=10001 in Docker Compose)."

  defp format_host_error(:port_forwarding_failed),
    do:
      "SSH connected, but Unix socket forwarding failed. Verify the remote Rex socket path and that OpenSSH AllowStreamLocalForwarding is enabled."

  defp format_host_error(:identity_file_not_accessible),
    do:
      "Mounted SSH key file was not found or is not readable by RexWeb. Verify the exact path (in-container path for Docker) and file ownership/permissions (0400/0600)."

  defp format_host_error(:identity_file_permissions),
    do:
      "Mounted SSH key file permissions are too open. Restrict the key file to mode 0400 or 0600."

  defp format_host_error(:remote_socket_discovery_failed),
    do:
      "SSH connected, but Rex socket discovery failed. Ensure 'rex' is running and on the remote PATH, or set Remote Socket explicitly."

  defp format_host_error(:permission_denied),
    do:
      "SSH authentication failed (permission denied). Check SSH username, authorized_keys on the remote host, passphrase-less key (BatchMode), or SSH Agent."

  defp format_host_error(:ssh_tunnel_not_started),
    do: "SSH tunnel is not connected. Click Connect or Test first."

  defp format_host_error(reason) when is_atom(reason),
    do: "Host operation failed: #{reason}"

  defp format_host_error(reason),
    do: "Host operation failed: #{inspect(reason)}"
end
