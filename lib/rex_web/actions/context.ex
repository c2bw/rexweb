defmodule RexWeb.Actions.Context do
  @moduledoc """
  Server-derived authorization and workspace context for action dispatch.

  Always constructed from authoritative LiveView assigns—never from
  browser-supplied target structs or client-claimed permissions.
  """

  alias RexWeb.Layout

  defstruct authenticated?: false,
            connection_status: :disconnected,
            stale?: true,
            sessions: [],
            selected_session_id: nil,
            view: nil,
            active_window: nil,
            focused_block_id: nil

  @type t :: %__MODULE__{
          authenticated?: boolean(),
          connection_status: atom(),
          stale?: boolean(),
          sessions: [map()],
          selected_session_id: String.t() | nil,
          view: Layout.view_t() | nil,
          active_window: Layout.window_t() | nil,
          focused_block_id: String.t() | nil
        }

  @spec from_assigns(map()) :: t()
  def from_assigns(assigns) when is_map(assigns) do
    view = Map.get(assigns, :view)
    active_window = Map.get(assigns, :active_window) || Layout.active_window(view)

    focused_block_id =
      case active_window do
        %{focused_block_id: id} when is_binary(id) -> id
        _ -> Layout.focused_terminal_id(active_window)
      end

    %__MODULE__{
      authenticated?: is_binary(Map.get(assigns, :session_token)),
      connection_status: Map.get(assigns, :connection_status, :disconnected),
      stale?: Map.get(assigns, :stale?, false) == true,
      sessions: Map.get(assigns, :sessions, []),
      selected_session_id: Map.get(assigns, :selected_session_id),
      view: view,
      active_window: active_window,
      focused_block_id: focused_block_id
    }
  end

  @spec connected?(t()) :: boolean()
  def connected?(%__MODULE__{connection_status: :connected, stale?: false}), do: true
  def connected?(_), do: false

  @spec has_session?(t()) :: boolean()
  def has_session?(%__MODULE__{selected_session_id: sid, view: %{} = _view})
      when is_binary(sid),
      do: true

  def has_session?(_), do: false

  @spec has_active_window?(t()) :: boolean()
  def has_active_window?(%__MODULE__{active_window: %{id: id}}) when is_binary(id), do: true
  def has_active_window?(_), do: false

  @spec session_exists?(t(), String.t()) :: boolean()
  def session_exists?(%__MODULE__{sessions: sessions}, sid) when is_binary(sid) do
    Enum.any?(sessions, &(&1.id == sid))
  end

  def session_exists?(_, _), do: false

  @spec window_exists?(t(), String.t()) :: boolean()
  def window_exists?(%__MODULE__{view: %{windows: windows}}, wid) when is_binary(wid) do
    Enum.any?(windows, &(&1.id == wid))
  end

  def window_exists?(_, _), do: false

  @spec block_exists?(t(), String.t()) :: boolean()
  def block_exists?(%__MODULE__{active_window: %{blocks: blocks}}, bid) when is_binary(bid) do
    Map.has_key?(blocks, bid)
  end

  def block_exists?(%__MODULE__{view: %{windows: windows}}, bid) when is_binary(bid) do
    Enum.any?(windows, &Map.has_key?(&1.blocks, bid))
  end

  def block_exists?(_, _), do: false

  @spec layer_exists?(t(), String.t()) :: boolean()
  def layer_exists?(%__MODULE__{view: %{windows: windows}}, lid) when is_binary(lid) do
    Enum.any?(windows, fn win ->
      Enum.any?(Map.get(win, :floating_layers, []), &(&1.id == lid))
    end)
  end

  def layer_exists?(_, _), do: false

  @spec terminal_exists?(t(), String.t()) :: boolean()
  def terminal_exists?(%__MODULE__{active_window: %{terminal_ids: tids}}, bid)
      when is_binary(bid) do
    bid in tids
  end

  def terminal_exists?(%__MODULE__{view: view}, bid) when is_binary(bid) do
    Layout.has_terminal?(view, bid)
  end

  def terminal_exists?(_, _), do: false

  @spec floating_block?(t(), String.t()) :: boolean()
  def floating_block?(%__MODULE__{active_window: win}, bid) when is_binary(bid) do
    Layout.floating_block?(win, bid)
  end

  def floating_block?(_, _), do: false

  @spec focused_terminal?(t()) :: boolean()
  def focused_terminal?(%__MODULE__{focused_block_id: bid} = ctx) when is_binary(bid) do
    terminal_exists?(ctx, bid)
  end

  def focused_terminal?(_), do: false

  @spec active_block_ids(t()) :: [String.t()]
  def active_block_ids(%__MODULE__{active_window: %{tree: tree} = win}) do
    tiled = Layout.leaf_ids(tree)

    floating =
      win
      |> Map.get(:floating_layers, [])
      |> Enum.reject(&(&1.state == "minimized"))
      |> Enum.flat_map(&Layout.leaf_ids(&1.tree))

    Enum.uniq(tiled ++ floating)
  end

  def active_block_ids(_), do: []

  @spec cycle_block_id(t(), :next | :prev) :: String.t() | nil
  def cycle_block_id(%__MODULE__{focused_block_id: current} = ctx, dir) do
    ids = active_block_ids(ctx)
    cycle_list(ids, current, dir)
  end

  @spec cycle_window_id(t(), :next | :prev) :: String.t() | nil
  def cycle_window_id(%__MODULE__{view: %{windows: windows}, active_window: %{id: current}}, dir) do
    ids = Enum.map(windows, & &1.id)
    cycle_list(ids, current, dir)
  end

  def cycle_window_id(_, _), do: nil

  @spec cycle_session_id(t(), :next | :prev) :: String.t() | nil
  def cycle_session_id(%__MODULE__{sessions: sessions, selected_session_id: current}, dir) do
    ids = Enum.map(sessions, & &1.id)
    cycle_list(ids, current, dir)
  end

  defp cycle_list(ids, _current, _dir) when length(ids) < 2, do: nil

  defp cycle_list(ids, current, dir) do
    idx = Enum.find_index(ids, &(&1 == current)) || 0
    len = length(ids)
    next_idx = if dir == :next, do: rem(idx + 1, len), else: rem(idx - 1 + len, len)
    Enum.at(ids, next_idx)
  end
end
