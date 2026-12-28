defmodule RexWeb.Actions.Dispatcher do
  @moduledoc """
  Server-side authorized action dispatcher.

  Validates every action against the static allowlist (`RexWeb.Actions.Registry`),
  derives resource identity from authoritative server state (`RexWeb.Actions.Context`),
  enforces destructive confirmation even when triggered via keyboard or crafted
  LiveView payloads, and preserves `:outcome_unknown` errors without replay.
  """

  alias RexWeb.Actions.{Action, Context, Registry}
  alias RexWeb.{Layout, WorkspaceController}

  @max_recent 5

  @type dispatch_result ::
          {:ok, map()}
          | {:confirm, Action.t(), map()}
          | {:error, atom(), String.t()}

  @spec dispatch(String.t(), map(), Context.t(), pid() | nil, keyword()) :: dispatch_result()
  def dispatch(action_id, raw_args, %Context{} = ctx, controller, opts \\ [])
      when is_map(raw_args) do
    controller_mod = Keyword.get(opts, :controller_mod, WorkspaceController)
    server_confirmed? = Keyword.get(opts, :confirmed, false) == true

    with {:ok, %Action{} = action} <- fetch_action(action_id),
         :ok <- check_auth(ctx),
         :ok <- check_availability(action, ctx),
         {:ok, validated} <- validate_args(action, raw_args, ctx) do
      if action.destructive and not server_confirmed? do
        {:confirm, action, validated}
      else
        execute(action, validated, ctx, controller, controller_mod)
      end
    end
  end

  @doc """
  Records an action ID in the bounded recent-actions list. Never stores
  arguments or sensitive data.
  """
  @spec record_recent([String.t()], String.t()) :: [String.t()]
  def record_recent(recent_ids, action_id)
      when is_list(recent_ids) and is_binary(action_id) do
    [action_id | Enum.reject(recent_ids, &(&1 == action_id))]
    |> Enum.take(@max_recent)
  end

  # --- Validation Steps ---

  defp fetch_action(action_id) do
    case Registry.fetch(action_id) do
      {:ok, action} -> {:ok, action}
      :error -> {:error, :unknown_action, "Unknown action"}
    end
  end

  defp check_auth(%Context{authenticated?: true}), do: :ok
  defp check_auth(_), do: {:error, :unauthorized, "Authentication required"}

  defp check_availability(%Action{availability: avail}, ctx) when is_function(avail, 1) do
    case avail.(ctx) do
      :available -> :ok
      {:unavailable, reason} -> {:error, :unavailable, reason}
    end
  end

  defp check_availability(_, _), do: :ok

  defp validate_args(%Action{validate_args: validator}, raw_args, ctx)
       when is_function(validator, 2) do
    case validator.(raw_args, ctx) do
      {:ok, validated} -> {:ok, validated}
      {:error, reason} -> {:error, :invalid_args, "Invalid action arguments: #{reason}"}
    end
  end

  defp validate_args(_, _, _), do: {:ok, %{}}

  # --- Execution ---

  defp execute(%Action{id: "workspace.focus_controls"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "workspace.focus_controls", ui_effect: :focus_workspace_controls}}
  end

  defp execute(%Action{id: "workspace.refresh"}, _args, _ctx, ctrl, mod) do
    if ctrl, do: mod.refresh(ctrl)
    {:ok, %{action_id: "workspace.refresh"}}
  end

  defp execute(%Action{id: "workspace.undo_close"}, _args, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.undo_close(ctrl) end) do
      {:ok, reopened} ->
        {:ok,
         %{
           action_id: "workspace.undo_close",
           focus_block_id: Map.get(reopened, "block_id")
         }}

      {:error, reason} ->
        format_exec_error("Undo close failed", reason)
    end
  end

  defp execute(%Action{id: "workspace.keymap"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "workspace.keymap", ui_effect: :toggle_keymap}}
  end

  defp execute(%Action{id: "workspace.appearance"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "workspace.appearance", ui_effect: {:open_panel, :appearance}}}
  end

  defp execute(%Action{id: "workspace.activity"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "workspace.activity", ui_effect: {:open_panel, :activity}}}
  end

  defp execute(%Action{id: "workspace.forwards"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "workspace.forwards", ui_effect: {:open_panel, :forwards}}}
  end

  defp execute(%Action{id: "workspace.token_usage"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "workspace.token_usage", ui_effect: {:open_panel, :token_usage}}}
  end

  defp execute(%Action{id: "workspace.toggle_sidebar"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "workspace.toggle_sidebar", ui_effect: :toggle_sidebar}}
  end

  defp execute(%Action{id: "workspace.toggle_zen"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "workspace.toggle_zen", ui_effect: :toggle_zen}}
  end

  defp execute(%Action{id: "appearance.toggle_theme"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "appearance.toggle_theme", ui_effect: {:prefs, "toggle-theme"}}}
  end

  defp execute(%Action{id: "appearance.font_inc"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "appearance.font_inc", ui_effect: {:prefs, "font-inc"}}}
  end

  defp execute(%Action{id: "appearance.font_dec"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "appearance.font_dec", ui_effect: {:prefs, "font-dec"}}}
  end

  defp execute(%Action{id: "appearance.toggle_sound"}, _args, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "appearance.toggle_sound", ui_effect: {:prefs, "toggle-sound"}}}
  end

  defp execute(%Action{id: "session.create"}, %{label: label}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.create_session(ctrl, label) end) do
      {:ok, id} -> {:ok, %{action_id: "session.create", session_id: id}}
      {:error, reason} -> format_exec_error("Create session failed", reason)
    end
  end

  defp execute(%Action{id: "session.rename"}, %{session_id: sid, label: label}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.rename_session(ctrl, sid, label) end) do
      :ok -> {:ok, %{action_id: "session.rename"}}
      {:error, reason} -> format_exec_error("Rename session failed", reason)
    end
  end

  defp execute(%Action{id: "session.select"}, %{session_id: sid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.select_session(ctrl, sid) end) do
      :ok -> {:ok, %{action_id: "session.select", session_id: sid}}
      {:error, reason} -> format_exec_error("Select session failed", reason)
    end
  end

  defp execute(%Action{id: "session.next"}, _args, ctx, ctrl, mod) do
    case Context.cycle_session_id(ctx, :next) do
      nil ->
        {:error, :unavailable, "No next session"}

      sid ->
        execute(
          %Action{id: "session.select", group: :session, title: "", description: ""},
          %{session_id: sid},
          ctx,
          ctrl,
          mod
        )
    end
  end

  defp execute(%Action{id: "session.prev"}, _args, ctx, ctrl, mod) do
    case Context.cycle_session_id(ctx, :prev) do
      nil ->
        {:error, :unavailable, "No previous session"}

      sid ->
        execute(
          %Action{id: "session.select", group: :session, title: "", description: ""},
          %{session_id: sid},
          ctx,
          ctrl,
          mod
        )
    end
  end

  defp execute(%Action{id: "session.close"}, %{session_id: sid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.destroy_session(ctrl, sid) end) do
      :ok -> {:ok, %{action_id: "session.close"}}
      {:error, reason} -> format_exec_error("Close session failed", reason)
    end
  end

  defp execute(%Action{id: "window.create"}, %{label: label}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.create_window(ctrl, label) end) do
      :ok -> {:ok, %{action_id: "window.create"}}
      {:error, reason} -> format_exec_error("New tab failed", reason)
    end
  end

  defp execute(%Action{id: "window.rename"}, %{window_id: wid, label: label}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.rename_window(ctrl, wid, label) end) do
      :ok -> {:ok, %{action_id: "window.rename"}}
      {:error, reason} -> format_exec_error("Rename tab failed", reason)
    end
  end

  defp execute(%Action{id: "window.select"}, %{window_id: wid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.focus_window(ctrl, wid) end) do
      :ok -> {:ok, %{action_id: "window.select", window_id: wid}}
      {:error, reason} -> format_exec_error("Switch tab failed", reason)
    end
  end

  defp execute(%Action{id: "window.next"}, _args, ctx, ctrl, mod) do
    case Context.cycle_window_id(ctx, :next) do
      nil ->
        {:error, :unavailable, "No next tab"}

      wid ->
        execute(
          %Action{id: "window.select", group: :tab, title: "", description: ""},
          %{window_id: wid},
          ctx,
          ctrl,
          mod
        )
    end
  end

  defp execute(%Action{id: "window.prev"}, _args, ctx, ctrl, mod) do
    case Context.cycle_window_id(ctx, :prev) do
      nil ->
        {:error, :unavailable, "No previous tab"}

      wid ->
        execute(
          %Action{id: "window.select", group: :tab, title: "", description: ""},
          %{window_id: wid},
          ctx,
          ctrl,
          mod
        )
    end
  end

  defp execute(%Action{id: "window.close"}, %{window_id: wid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.close_window(ctrl, wid) end) do
      :ok -> {:ok, %{action_id: "window.close"}}
      {:error, reason} -> format_exec_error("Close tab failed", reason)
    end
  end

  defp execute(%Action{id: move_dir}, _args, ctx, ctrl, mod)
       when move_dir in ["window.move_left", "window.move_right"] do
    windows = (ctx.view && ctx.view.windows) || []
    current_id = ctx.active_window && ctx.active_window.id
    idx = Enum.find_index(windows, &(&1.id == current_id))

    cond do
      is_nil(idx) or length(windows) < 2 ->
        {:error, :unavailable, "Cannot reorder tab"}

      move_dir == "window.move_left" and idx > 0 ->
        before_id = Enum.at(windows, idx - 1).id

        case call_ctrl(ctrl, fn -> mod.move_window(ctrl, current_id, before_id) end) do
          :ok -> {:ok, %{action_id: move_dir}}
          {:error, reason} -> format_exec_error("Move tab failed", reason)
        end

      move_dir == "window.move_right" and idx < length(windows) - 1 ->
        before_id = if idx + 2 < length(windows), do: Enum.at(windows, idx + 2).id, else: nil

        case call_ctrl(ctrl, fn -> mod.move_window(ctrl, current_id, before_id) end) do
          :ok -> {:ok, %{action_id: move_dir}}
          {:error, reason} -> format_exec_error("Move tab failed", reason)
        end

      true ->
        {:error, :unavailable, "Tab is already at edge"}
    end
  end

  defp execute(%Action{id: "window.transfer_next"}, _args, ctx, ctrl, mod) do
    wid = ctx.active_window && ctx.active_window.id
    dest_sid = Context.cycle_session_id(ctx, :next)

    if is_binary(wid) and is_binary(dest_sid) do
      case call_ctrl(ctrl, fn -> mod.transfer_window(ctrl, wid, dest_sid) end) do
        :ok -> {:ok, %{action_id: "window.transfer_next"}}
        {:error, reason} -> format_exec_error("Transfer tab failed", reason)
      end
    else
      {:error, :unavailable, "No destination session available"}
    end
  end

  defp execute(%Action{id: "pane.split_right"}, %{block_id: bid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.split_block(ctrl, bid, :horizontal) end) do
      :ok -> {:ok, %{action_id: "pane.split_right"}}
      {:error, reason} -> format_exec_error("Split pane failed", reason)
    end
  end

  defp execute(%Action{id: "pane.split_down"}, %{block_id: bid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.split_block(ctrl, bid, :vertical) end) do
      :ok -> {:ok, %{action_id: "pane.split_down"}}
      {:error, reason} -> format_exec_error("Split pane failed", reason)
    end
  end

  defp execute(%Action{id: "pane.focus"}, %{block_id: bid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.focus_block(ctrl, bid) end) do
      :ok -> {:ok, %{action_id: "pane.focus", focus_block_id: bid}}
      {:error, reason} -> format_exec_error("Focus pane failed", reason)
    end
  end

  defp execute(%Action{id: "pane.focus_next"}, _args, ctx, ctrl, mod) do
    case Context.cycle_block_id(ctx, :next) do
      nil ->
        {:error, :unavailable, "No next pane"}

      bid ->
        execute(
          %Action{id: "pane.focus", group: :pane, title: "", description: ""},
          %{block_id: bid},
          ctx,
          ctrl,
          mod
        )
    end
  end

  defp execute(%Action{id: "pane.focus_prev"}, _args, ctx, ctrl, mod) do
    case Context.cycle_block_id(ctx, :prev) do
      nil ->
        {:error, :unavailable, "No previous pane"}

      bid ->
        execute(
          %Action{id: "pane.focus", group: :pane, title: "", description: ""},
          %{block_id: bid},
          ctx,
          ctrl,
          mod
        )
    end
  end

  defp execute(%Action{id: dir_action}, _args, ctx, ctrl, mod)
       when dir_action in [
              "pane.focus_left",
              "pane.focus_right",
              "pane.focus_up",
              "pane.focus_down"
            ] do
    dir =
      case dir_action do
        "pane.focus_left" -> :left
        "pane.focus_right" -> :right
        "pane.focus_up" -> :up
        "pane.focus_down" -> :down
      end

    tree = ctx.active_window && ctx.active_window.tree

    case Layout.neighbor_block_id(tree, ctx.focused_block_id, dir) do
      nil ->
        {:error, :unavailable, "No adjacent pane #{dir}"}

      bid ->
        execute(
          %Action{id: "pane.focus", group: :pane, title: "", description: ""},
          %{block_id: bid},
          ctx,
          ctrl,
          mod
        )
    end
  end

  defp execute(%Action{id: resize_action}, _args, ctx, ctrl, mod)
       when resize_action in ["pane.resize_grow", "pane.resize_shrink"] do
    tree = ctx.active_window && ctx.active_window.tree
    delta = if resize_action == "pane.resize_grow", do: 0.05, else: -0.05

    case Layout.parent_split(tree, ctx.focused_block_id) do
      {%{first_block_id: first, second_block_id: second, direction: dir, ratio: ratio}, side}
      when is_binary(first) and is_binary(second) ->
        adjusted = if side == :before, do: ratio + delta, else: ratio - delta
        clamped = adjusted |> max(0.1) |> min(0.9)

        if abs(clamped - ratio) < 0.0001 do
          {:ok, %{action_id: resize_action, focus_block_id: ctx.focused_block_id}}
        else
          case call_ctrl(ctrl, fn -> mod.resize_split(ctrl, first, second, dir, clamped) end) do
            :ok -> {:ok, %{action_id: resize_action, focus_block_id: ctx.focused_block_id}}
            {:error, reason} -> format_exec_error("Resize split failed", reason)
          end
        end

      _ ->
        {:error, :unavailable, "Focused pane is not inside a split"}
    end
  end

  defp execute(%Action{id: "pane.copy_mode"}, %{block_id: bid}, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "pane.copy_mode", ui_effect: {:toggle_copy_mode, bid}}}
  end

  defp execute(%Action{id: "pane.zoom"}, %{block_id: bid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.zoom_block(ctrl, bid, :toggle) end) do
      :ok -> {:ok, %{action_id: "pane.zoom", focus_block_id: bid}}
      {:error, reason} -> format_exec_error("Zoom failed", reason)
    end
  end

  defp execute(%Action{id: "pane.search"}, %{block_id: bid}, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "pane.search", ui_effect: {:toggle_search, bid}}}
  end

  defp execute(%Action{id: "pane.resnapshot"}, %{block_id: bid}, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "pane.resnapshot", ui_effect: {:resnapshot, bid}}}
  end

  defp execute(%Action{id: "pane.takeover"}, %{block_id: bid}, _ctx, _ctrl, _mod) do
    {:ok, %{action_id: "pane.takeover", ui_effect: {:takeover, bid}}}
  end

  defp execute(%Action{id: "pane.close"}, %{block_id: bid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.close_block(ctrl, bid) end) do
      :ok -> {:ok, %{action_id: "pane.close"}}
      {:error, reason} -> format_exec_error("Close pane failed", reason)
    end
  end

  defp execute(%Action{id: "pane.rename"}, %{block_id: bid, label: label}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.rename_block(ctrl, bid, label) end) do
      :ok -> {:ok, %{action_id: "pane.rename", focus_block_id: bid}}
      {:error, reason} -> format_exec_error("Rename pane failed", reason)
    end
  end

  defp execute(%Action{id: "pane.swap_next"}, _args, ctx, ctrl, mod) do
    current = ctx.focused_block_id
    other = Context.cycle_block_id(ctx, :next)

    if is_binary(current) and is_binary(other) and current != other do
      case call_ctrl(ctrl, fn -> mod.swap_blocks(ctrl, current, other) end) do
        :ok -> {:ok, %{action_id: "pane.swap_next", focus_block_id: current}}
        {:error, reason} -> format_exec_error("Swap panes failed", reason)
      end
    else
      {:error, :unavailable, "No second pane to swap with"}
    end
  end

  defp execute(%Action{id: "pane.balance"}, _args, ctx, ctrl, mod) do
    tree = ctx.active_window && ctx.active_window.tree

    case Layout.parent_split(tree, ctx.focused_block_id) do
      {%{first_block_id: first, second_block_id: second, direction: dir}, _side}
      when is_binary(first) and is_binary(second) ->
        case call_ctrl(ctrl, fn -> mod.resize_split(ctrl, first, second, dir, 0.5) end) do
          :ok -> {:ok, %{action_id: "pane.balance", focus_block_id: ctx.focused_block_id}}
          {:error, reason} -> format_exec_error("Balance split failed", reason)
        end

      _ ->
        {:error, :unavailable, "Focused pane is not inside a split"}
    end
  end

  defp execute(%Action{id: "pane.float"}, %{block_id: bid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.float_block(ctrl, bid) end) do
      :ok -> {:ok, %{action_id: "pane.float", focus_block_id: bid}}
      {:error, reason} -> format_exec_error("Float pane failed", reason)
    end
  end

  defp execute(%Action{id: "layer.close"}, %{layer_id: lid}, _ctx, ctrl, mod) do
    case call_ctrl(ctrl, fn -> mod.close_layer(ctrl, lid) end) do
      :ok -> {:ok, %{action_id: "layer.close"}}
      {:error, reason} -> format_exec_error("Close layer failed", reason)
    end
  end

  defp call_ctrl(nil, _fun), do: {:error, :not_connected}
  defp call_ctrl(_ctrl, fun), do: fun.()

  defp format_exec_error(prefix, :outcome_unknown) do
    {:error, :outcome_unknown,
     "#{prefix}: outcome unknown (refresh workspace to verify state before retrying)"}
  end

  defp format_exec_error(prefix, "outcome_unknown") do
    {:error, :outcome_unknown,
     "#{prefix}: outcome unknown (refresh workspace to verify state before retrying)"}
  end

  defp format_exec_error(prefix, %{outcome: :outcome_unknown}) do
    {:error, :outcome_unknown,
     "#{prefix}: outcome unknown (refresh workspace to verify state before retrying)"}
  end

  defp format_exec_error(prefix, reason) do
    {:error, :execution_failed, "#{prefix}: #{reason}"}
  end
end
