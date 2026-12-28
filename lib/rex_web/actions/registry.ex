defmodule RexWeb.Actions.Registry do
  @moduledoc """
  Static allowlisted catalog of RexWeb application actions.

  Only actions registered here can be dispatched from menus, buttons, the
  command palette, or keyboard shortcuts. Arbitrary RPC method names, scripts,
  or shell commands are never accepted.
  """

  alias RexWeb.Actions.{Action, Context}

  @max_label_bytes 120

  @group_order %{
    session: 1,
    tab: 2,
    pane: 3,
    workspace: 4,
    appearance: 5
  }

  @spec all() :: [Action.t()]
  def all do
    [
      # --- Session actions ---
      %Action{
        id: "session.create",
        group: :session,
        title: "New Session",
        description: "Create a new Rex session with a terminal pane",
        shortcut: "Alt+Shift+N",
        availability: &require_connected/1,
        validate_args: &validate_optional_label/2
      },
      %Action{
        id: "session.rename",
        group: :session,
        title: "Rename Current Session",
        description: "Change the label of the active Rex session",
        input_prompt: %{field: "label", placeholder: "New session label…", submit: "Rename"},
        availability: &require_session/1,
        validate_args: &validate_session_rename/2
      },
      %Action{
        id: "session.next",
        group: :session,
        title: "Next Session",
        description: "Switch to the next Rex session",
        availability: &require_multiple_sessions/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "session.prev",
        group: :session,
        title: "Previous Session",
        description: "Switch to the previous Rex session",
        availability: &require_multiple_sessions/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "session.select",
        group: :session,
        title: "Select Session",
        description: "Switch to a specific Rex session",
        availability: &require_connected/1,
        validate_args: &validate_session_id/2
      },
      %Action{
        id: "session.close",
        group: :session,
        title: "Destroy Current Session",
        description: "Permanently destroy this Rex session and all its running terminals",
        destructive: true,
        confirm_message: "Destroy this Rex session and all its running terminals?",
        availability: &require_session/1,
        validate_args: &validate_optional_session_id/2
      },

      # --- Tab (Window) actions ---
      %Action{
        id: "window.create",
        group: :tab,
        title: "New Tab",
        description: "Create a new tab in the current Rex session",
        shortcut: "Alt+Shift+T",
        availability: &require_session/1,
        validate_args: &validate_optional_label/2
      },
      %Action{
        id: "window.rename",
        group: :tab,
        title: "Rename Current Tab",
        description: "Change the label of the active tab",
        input_prompt: %{field: "label", placeholder: "New tab label…", submit: "Rename"},
        availability: &require_window/1,
        validate_args: &validate_window_rename/2
      },
      %Action{
        id: "window.next",
        group: :tab,
        title: "Next Tab",
        description: "Switch to the next tab in the current session",
        shortcut: "Alt+]",
        availability: &require_multiple_windows/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "window.prev",
        group: :tab,
        title: "Previous Tab",
        description: "Switch to the previous tab in the current session",
        shortcut: "Alt+[",
        availability: &require_multiple_windows/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "window.select",
        group: :tab,
        title: "Select Tab",
        description: "Focus a specific tab in the current session",
        availability: &require_session/1,
        validate_args: &validate_window_id/2
      },
      %Action{
        id: "window.close",
        group: :tab,
        title: "Close Current Tab",
        description: "Close this tab and terminate all terminals inside it",
        destructive: true,
        confirm_message: "Close this tab and all terminals inside it?",
        availability: &require_window/1,
        validate_args: &validate_optional_window_id/2
      },
      %Action{
        id: "window.move_left",
        group: :tab,
        title: "Move Tab Left",
        description: "Reorder the active tab one position to the left",
        availability: &require_window_can_move_left/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "window.move_right",
        group: :tab,
        title: "Move Tab Right",
        description: "Reorder the active tab one position to the right",
        availability: &require_window_can_move_right/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "window.transfer_next",
        group: :tab,
        title: "Transfer Tab to Next Session",
        description: "Move the active tab and its live processes to the next Rex session",
        availability: &require_transfer_target/1,
        validate_args: &no_args/2
      },

      # --- Pane (Block) actions ---
      %Action{
        id: "pane.split_right",
        group: :pane,
        title: "Split Pane Right",
        description: "Split the focused terminal horizontally to the right",
        shortcut: "Alt+Shift+D",
        availability: &require_focused_terminal/1,
        validate_args: &validate_optional_terminal_id/2
      },
      %Action{
        id: "pane.split_down",
        group: :pane,
        title: "Split Pane Down",
        description: "Split the focused terminal vertically downward",
        shortcut: "Alt+Shift+E",
        availability: &require_focused_terminal/1,
        validate_args: &validate_optional_terminal_id/2
      },
      %Action{
        id: "pane.focus_next",
        group: :pane,
        title: "Focus Next Pane",
        description: "Move keyboard focus to the next pane in the active tab",
        shortcut: "Alt+.",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.focus_prev",
        group: :pane,
        title: "Focus Previous Pane",
        description: "Move keyboard focus to the previous pane in the active tab",
        shortcut: "Alt+,",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.focus_left",
        group: :pane,
        title: "Focus Pane Left",
        description: "Move keyboard focus to the adjacent pane to the left",
        shortcut: "Alt+Shift+H",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.focus_right",
        group: :pane,
        title: "Focus Pane Right",
        description: "Move keyboard focus to the adjacent pane to the right",
        shortcut: "Alt+Shift+L",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.focus_up",
        group: :pane,
        title: "Focus Pane Up",
        description: "Move keyboard focus to the adjacent pane above",
        shortcut: "Alt+Shift+K",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.focus_down",
        group: :pane,
        title: "Focus Pane Down",
        description: "Move keyboard focus to the adjacent pane below",
        shortcut: "Alt+Shift+J",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.resize_grow",
        group: :pane,
        title: "Grow Focused Split Pane",
        description: "Increase the split ratio of the focused pane using keyboard",
        shortcut: "Alt+=",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.resize_shrink",
        group: :pane,
        title: "Shrink Focused Split Pane",
        description: "Decrease the split ratio of the focused pane using keyboard",
        shortcut: "Alt+-",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.copy_mode",
        group: :pane,
        title: "Toggle Web Copy Mode",
        description: "Enter or exit web-specific keyboard scrollback navigation and copy mode",
        shortcut: "Alt+Shift+C",
        availability: &require_focused_terminal/1,
        validate_args: &validate_optional_terminal_id/2
      },
      %Action{
        id: "pane.focus",
        group: :pane,
        title: "Focus Pane",
        description: "Focus a specific pane in the active session",
        availability: &require_window/1,
        validate_args: &validate_block_id/2
      },
      %Action{
        id: "pane.zoom",
        group: :pane,
        title: "Toggle Pane Zoom",
        description: "Expand or restore the focused pane in the current tab",
        shortcut: "Alt+Shift+Z",
        availability: &require_tiled_focused_terminal/1,
        validate_args: &validate_optional_terminal_id/2
      },
      %Action{
        id: "pane.search",
        group: :pane,
        title: "Find in Terminal",
        description: "Open or close scrollback search for the focused terminal",
        shortcut: "Alt+Shift+F",
        availability: &require_focused_terminal/1,
        validate_args: &validate_optional_terminal_id/2
      },
      %Action{
        id: "pane.resnapshot",
        group: :pane,
        title: "Resnapshot Terminal",
        description: "Request a fresh verified GHOSTSNP snapshot for the focused terminal",
        availability: &require_focused_terminal/1,
        validate_args: &validate_optional_terminal_id/2
      },
      %Action{
        id: "pane.takeover",
        group: :pane,
        title: "Take Over Pane Writer Lease",
        description: "Claim the RexWeb writer and resize lease for the focused terminal",
        availability: &require_focused_terminal/1,
        validate_args: &validate_optional_terminal_id/2
      },
      %Action{
        id: "pane.close",
        group: :pane,
        title: "Close Current Pane",
        description: "Close the focused pane and terminate its running process",
        destructive: true,
        confirm_message: "Close this pane and terminate its running process?",
        availability: &require_focused_block/1,
        validate_args: &validate_optional_block_id/2
      },
      %Action{
        id: "pane.rename",
        group: :pane,
        title: "Rename Focused Pane",
        description: "Change the label of the focused pane on the Rex server",
        input_prompt: %{field: "label", placeholder: "New pane label…", submit: "Rename"},
        availability: &require_focused_block/1,
        validate_args: &validate_block_rename/2
      },
      %Action{
        id: "pane.swap_next",
        group: :pane,
        title: "Swap Pane with Next",
        description:
          "Swap the focused pane with the next pane while preserving running processes",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.balance",
        group: :pane,
        title: "Balance Focused Split (50/50)",
        description: "Reset the enclosing split ratio of the focused pane to 50/50",
        availability: &require_multiple_blocks/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "pane.float",
        group: :pane,
        title: "Float Focused Pane",
        description:
          "Move the focused pane into a floating layer while keeping its process alive",
        availability: &require_tiled_focused_block/1,
        validate_args: &validate_optional_block_id/2
      },

      # --- Workspace actions ---
      %Action{
        id: "workspace.focus_controls",
        group: :workspace,
        title: "Focus Workspace Controls",
        description: "Move keyboard focus from the terminal to the toolbar",
        shortcut: "Alt+Shift+M",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "workspace.refresh",
        group: :workspace,
        title: "Refresh Workspace",
        description: "Reconnect or refetch authoritative session and layout state from Rex",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "workspace.undo_close",
        group: :workspace,
        title: "Undo Close",
        description: "Reopen the most recently closed pane, tab, or session",
        shortcut: "Ctrl+Shift+U",
        availability: &require_connected/1,
        validate_args: &no_args/2
      },
      %Action{
        id: "workspace.keymap",
        group: :workspace,
        title: "Show Keyboard Shortcuts & Rex Keymap",
        description:
          "Inspect browser-safe shortcuts, prefix sequences, and read-only Rex bindings",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "workspace.appearance",
        group: :appearance,
        title: "Open Appearance & Theme Settings",
        description:
          "Choose curated themes, font family, cursor style, or import a Ghostty theme",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "workspace.activity",
        group: :workspace,
        title: "Open Hosts & Activity Center",
        description: "Inspect configured Rex hosts and global program status activity",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "workspace.token_usage",
        group: :workspace,
        title: "Open Token Usage",
        description: "See how many tokens the coding harnesses on your hosts use",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "workspace.toggle_sidebar",
        group: :workspace,
        title: "Toggle Sessions Sidebar",
        description: "Collapse or expand the desktop sessions sidebar",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "workspace.toggle_zen",
        group: :workspace,
        title: "Toggle Zen Focus Mode",
        description: "Hide workspace chrome to maximize terminal space",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "workspace.forwards",
        group: :workspace,
        title: "Open Port Forwards & File Downloads",
        description: "Manage 127.0.0.1 loopback port forwards and validate Linux file downloads",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "layer.close",
        group: :pane,
        title: "Close Floating Layer",
        description: "Close a floating layer and terminate its running processes",
        destructive: true,
        confirm_message: "Close this floating layer and terminate its running processes?",
        availability: &require_window/1,
        validate_args: &validate_layer_id/2
      },

      # --- Appearance / settings actions ---
      %Action{
        id: "appearance.toggle_theme",
        group: :appearance,
        title: "Toggle Light / Dark Theme",
        description: "Switch local browser terminal theme between dark and light",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "appearance.font_inc",
        group: :appearance,
        title: "Increase Terminal Font Size",
        description: "Increase local browser terminal font size",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "appearance.font_dec",
        group: :appearance,
        title: "Decrease Terminal Font Size",
        description: "Decrease local browser terminal font size",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      },
      %Action{
        id: "appearance.toggle_sound",
        group: :appearance,
        title: "Toggle Activity Notification Sounds",
        description:
          "Enable or disable local browser audio cues when harnesses finish or need attention",
        availability: fn _ctx -> :available end,
        validate_args: &no_args/2
      }
    ]
  end

  @spec fetch(String.t()) :: {:ok, Action.t()} | :error
  def fetch(action_id) when is_binary(action_id) do
    case Enum.find(all(), &(&1.id == action_id)) do
      %Action{} = action -> {:ok, action}
      nil -> :error
    end
  end

  def fetch(_), do: :error

  @doc """
  Returns palette-ready action entries annotated with availability and ranked
  by fuzzy match against `query` (or recency when `query` is empty).

  Internal selection actions that require an explicit ID (`session.select`,
  `window.select`, `pane.focus`) are omitted from the flat palette list unless
  `include_parameterized: true` is passed.
  """
  @spec list_for_palette(Context.t(), String.t(), [String.t()], keyword()) :: [map()]
  def list_for_palette(%Context{} = ctx, query \\ "", recent_ids \\ [], opts \\ []) do
    include_param? = Keyword.get(opts, :include_parameterized, false)
    trimmed = query |> to_string() |> String.trim()

    all()
    |> Enum.reject(fn a ->
      not include_param? and
        a.id in ["session.select", "window.select", "pane.focus", "layer.close"]
    end)
    |> Enum.map(fn action ->
      {available?, reason} =
        case action.availability.(ctx) do
          :available -> {true, nil}
          {:unavailable, msg} -> {false, msg}
        end

      score = fuzzy_score(trimmed, action)
      recent_rank = Enum.find_index(recent_ids, &(&1 == action.id))

      %{
        action: action,
        id: action.id,
        group: action.group,
        group_label: group_label(action.group),
        title: action.title,
        description: action.description,
        shortcut: action.shortcut,
        destructive: action.destructive,
        available?: available?,
        unavailable_reason: reason,
        recent?: not is_nil(recent_rank),
        recent_rank: recent_rank || 999,
        score: score
      }
    end)
    |> Enum.filter(fn entry -> trimmed == "" or entry.score > 0 end)
    |> Enum.sort_by(fn entry ->
      if trimmed == "" do
        {
          if(entry.recent?, do: 0, else: 1),
          entry.recent_rank,
          Map.get(@group_order, entry.group, 99),
          entry.title
        }
      else
        {
          if(entry.available?, do: 0, else: 1),
          -entry.score,
          Map.get(@group_order, entry.group, 99),
          entry.title
        }
      end
    end)
  end

  @spec group_label(Action.group()) :: String.t()
  def group_label(:session), do: "Sessions"
  def group_label(:tab), do: "Tabs"
  def group_label(:pane), do: "Panes"
  def group_label(:workspace), do: "Workspace"
  def group_label(:appearance), do: "Appearance"

  @doc """
  Deterministic fuzzy matcher scoring `query` against an action's title,
  group, ID, and description. Returns 0 when no match.
  """
  @spec fuzzy_score(String.t(), Action.t()) :: non_neg_integer()
  def fuzzy_score("", _action), do: 1

  def fuzzy_score(query, %Action{} = action) when is_binary(query) do
    q = String.downcase(query)
    title = String.downcase(action.title)
    desc = String.downcase(action.description)
    id = String.downcase(action.id)
    group = String.downcase(group_label(action.group))

    cond do
      title == q or id == q -> 1000
      String.starts_with?(title, q) -> 800
      String.contains?(title, q) -> 600
      String.contains?(id, q) or String.contains?(group, q) -> 450
      String.contains?(desc, q) -> 300
      subsequence_match?(q, title) -> 200
      subsequence_match?(q, "#{group} #{title}") -> 120
      true -> 0
    end
  end

  defp subsequence_match?(needle, haystack) do
    do_subsequence(String.graphemes(needle), String.graphemes(haystack))
  end

  defp do_subsequence([], _haystack), do: true
  defp do_subsequence(_, []), do: false
  defp do_subsequence([c | rest_n], [c | rest_h]), do: do_subsequence(rest_n, rest_h)
  defp do_subsequence(needle, [_ | rest_h]), do: do_subsequence(needle, rest_h)

  # --- Availability Checks ---

  defp require_connected(%Context{} = ctx) do
    if Context.connected?(ctx), do: :available, else: {:unavailable, "Rex server disconnected"}
  end

  defp require_session(%Context{} = ctx) do
    cond do
      not Context.connected?(ctx) -> {:unavailable, "Rex server disconnected"}
      not Context.has_session?(ctx) -> {:unavailable, "No active session selected"}
      true -> :available
    end
  end

  defp require_multiple_sessions(%Context{} = ctx) do
    cond do
      not Context.connected?(ctx) -> {:unavailable, "Rex server disconnected"}
      length(ctx.sessions) < 2 -> {:unavailable, "Requires at least two sessions"}
      true -> :available
    end
  end

  defp require_window(%Context{} = ctx) do
    case require_session(ctx) do
      :available ->
        if Context.has_active_window?(ctx), do: :available, else: {:unavailable, "No active tab"}

      err ->
        err
    end
  end

  defp require_multiple_windows(%Context{} = ctx) do
    case require_window(ctx) do
      :available ->
        if length(ctx.view.windows) >= 2,
          do: :available,
          else: {:unavailable, "Requires at least two tabs"}

      err ->
        err
    end
  end

  defp require_focused_block(%Context{} = ctx) do
    case require_window(ctx) do
      :available ->
        if is_binary(ctx.focused_block_id),
          do: :available,
          else: {:unavailable, "No focused pane"}

      err ->
        err
    end
  end

  defp require_focused_terminal(%Context{} = ctx) do
    case require_focused_block(ctx) do
      :available ->
        if Context.focused_terminal?(ctx),
          do: :available,
          else: {:unavailable, "Focused pane is not a terminal"}

      err ->
        err
    end
  end

  defp require_multiple_blocks(%Context{} = ctx) do
    case require_window(ctx) do
      :available ->
        if length(Context.active_block_ids(ctx)) >= 2,
          do: :available,
          else: {:unavailable, "Requires at least two panes"}

      err ->
        err
    end
  end

  defp require_window_can_move_left(%Context{} = ctx) do
    case require_multiple_windows(ctx) do
      :available ->
        windows = ctx.view.windows
        idx = Enum.find_index(windows, &(&1.id == ctx.active_window.id))

        if is_integer(idx) and idx > 0,
          do: :available,
          else: {:unavailable, "Tab is already at left edge"}

      err ->
        err
    end
  end

  defp require_window_can_move_right(%Context{} = ctx) do
    case require_multiple_windows(ctx) do
      :available ->
        windows = ctx.view.windows
        idx = Enum.find_index(windows, &(&1.id == ctx.active_window.id))

        if is_integer(idx) and idx < length(windows) - 1,
          do: :available,
          else: {:unavailable, "Tab is already at right edge"}

      err ->
        err
    end
  end

  defp require_tiled_focused_block(%Context{} = ctx) do
    case require_focused_block(ctx) do
      :available ->
        if Context.floating_block?(ctx, ctx.focused_block_id),
          do: {:unavailable, "Pane is already floating"},
          else: :available

      err ->
        err
    end
  end

  defp require_tiled_focused_terminal(%Context{} = ctx) do
    case require_focused_terminal(ctx) do
      :available ->
        if Context.floating_block?(ctx, ctx.focused_block_id),
          do: {:unavailable, "Floating panes cannot be zoomed"},
          else: :available

      err ->
        err
    end
  end

  defp require_transfer_target(%Context{} = ctx) do
    with :available <- require_window(ctx),
         :available <- require_multiple_sessions(ctx) do
      :available
    end
  end

  # --- Argument Validators ---

  defp no_args(_args, _ctx), do: {:ok, %{}}

  defp valid_label_chars?(str) when is_binary(str) do
    String.valid?(str) and not Regex.match?(~r/[\x00-\x1F\x7F]/, str)
  end

  defp validate_optional_label(args, _ctx) do
    case Map.get(args, "label") do
      nil ->
        {:ok, %{label: nil}}

      label when is_binary(label) ->
        trimmed = String.trim(label)

        cond do
          not valid_label_chars?(trimmed) -> {:error, :invalid_label}
          byte_size(trimmed) > @max_label_bytes -> {:error, :label_too_long}
          true -> {:ok, %{label: if(trimmed == "", do: nil, else: trimmed)}}
        end

      _ ->
        {:error, :invalid_label}
    end
  end

  defp validate_required_label(args) do
    case Map.get(args, "label") do
      label when is_binary(label) ->
        trimmed = String.trim(label)

        cond do
          not valid_label_chars?(trimmed) -> {:error, :invalid_label}
          trimmed == "" -> {:error, :empty_label}
          byte_size(trimmed) > @max_label_bytes -> {:error, :label_too_long}
          true -> {:ok, trimmed}
        end

      _ ->
        {:error, :missing_label}
    end
  end

  defp validate_session_id(args, ctx) do
    sid = Map.get(args, "session_id")

    if is_binary(sid) and Context.session_exists?(ctx, sid) do
      {:ok, %{session_id: sid}}
    else
      {:error, :invalid_session}
    end
  end

  defp validate_optional_session_id(args, ctx) do
    sid = Map.get(args, "session_id") || ctx.selected_session_id

    if is_binary(sid) and Context.session_exists?(ctx, sid) do
      {:ok, %{session_id: sid}}
    else
      {:error, :invalid_session}
    end
  end

  defp validate_session_rename(args, ctx) do
    with {:ok, %{session_id: sid}} <- validate_optional_session_id(args, ctx),
         {:ok, label} <- validate_required_label(args) do
      {:ok, %{session_id: sid, label: label}}
    end
  end

  defp validate_window_id(args, ctx) do
    wid = Map.get(args, "window_id")

    if is_binary(wid) and Context.window_exists?(ctx, wid) do
      {:ok, %{window_id: wid}}
    else
      {:error, :invalid_window}
    end
  end

  defp validate_optional_window_id(args, ctx) do
    wid = Map.get(args, "window_id") || (ctx.active_window && ctx.active_window.id)

    if is_binary(wid) and Context.window_exists?(ctx, wid) do
      {:ok, %{window_id: wid}}
    else
      {:error, :invalid_window}
    end
  end

  defp validate_window_rename(args, ctx) do
    with {:ok, %{window_id: wid}} <- validate_optional_window_id(args, ctx),
         {:ok, label} <- validate_required_label(args) do
      {:ok, %{window_id: wid, label: label}}
    end
  end

  defp validate_block_id(args, ctx) do
    bid = Map.get(args, "block_id")

    if is_binary(bid) and Context.block_exists?(ctx, bid) do
      {:ok, %{block_id: bid}}
    else
      {:error, :invalid_block}
    end
  end

  defp validate_optional_block_id(args, ctx) do
    bid = Map.get(args, "block_id") || ctx.focused_block_id

    if is_binary(bid) and Context.block_exists?(ctx, bid) do
      {:ok, %{block_id: bid}}
    else
      {:error, :invalid_block}
    end
  end

  defp validate_block_rename(args, ctx) do
    with {:ok, %{block_id: bid}} <- validate_optional_block_id(args, ctx),
         {:ok, label} <- validate_required_label(args) do
      {:ok, %{block_id: bid, label: label}}
    end
  end

  defp validate_optional_terminal_id(args, ctx) do
    bid = Map.get(args, "block_id") || ctx.focused_block_id

    if is_binary(bid) and Context.terminal_exists?(ctx, bid) do
      {:ok, %{block_id: bid}}
    else
      {:error, :invalid_terminal}
    end
  end

  defp validate_layer_id(args, ctx) do
    lid = Map.get(args, "layer_id")

    if is_binary(lid) and Context.layer_exists?(ctx, lid) do
      {:ok, %{layer_id: lid}}
    else
      {:error, :invalid_layer}
    end
  end
end
