defmodule RexWeb.Layout do
  @moduledoc """
  Pure validated projection of Rex `session.view` windows, layers, and
  recursive split layouts.

  Design invariants:
  - Preserves stable `window_id`, `split_id`, and `block_id` identities so
    unrelated LiveView updates never remount existing terminal hooks.
  - Projects non-terminal blocks as safe placeholder leaves without mutating
    or removing them.
  - Reports unsupported floating layers without discarding or rewriting them.
  """

  @type block_info :: %{
          id: String.t(),
          label: String.t(),
          creator_name: String.t() | nil,
          flavor: String.t() | nil,
          terminal?: boolean(),
          owner: String.t() | nil
        }

  @type node_t ::
          {:leaf, block_info()}
          | {:split,
             %{
               id: String.t(),
               direction: :horizontal | :vertical,
               ratio: float(),
               before: node_t(),
               after: node_t(),
               first_block_id: String.t() | nil,
               second_block_id: String.t() | nil
             }}

  @type floating_layer_t :: %{
          id: String.t(),
          kind: String.t(),
          state: String.t(),
          bounds: {float(), float(), float(), float()},
          tree: node_t() | nil,
          blocks: %{String.t() => block_info()},
          terminal_ids: [String.t()]
        }

  @type window_t :: %{
          id: String.t(),
          label: String.t(),
          focused_block_id: String.t() | nil,
          tree: node_t() | nil,
          tiled_zoomed_block_id: String.t() | nil,
          blocks: %{String.t() => block_info()},
          terminal_ids: [String.t()],
          floating_layers: [floating_layer_t()],
          floating_layer_count: non_neg_integer()
        }

  @type view_t :: %{
          session_id: String.t(),
          label: String.t(),
          revision: non_neg_integer(),
          active_window_id: String.t() | nil,
          windows: [window_t()]
        }

  @doc """
  Projects a raw Rex `session.view` map into a validated `view_t()`.
  """
  def project_view(%{"session_id" => session_id} = raw) do
    windows =
      raw
      |> Map.get("windows", [])
      |> Enum.map(&project_window/1)

    active_window_id =
      case Map.get(raw, "active_window_id") do
        id when is_binary(id) ->
          if Enum.any?(windows, &(&1.id == id)), do: id, else: first_window_id(windows)

        _ ->
          first_window_id(windows)
      end

    %{
      session_id: session_id,
      label: non_empty_label(Map.get(raw, "label"), session_id),
      revision: Map.get(raw, "revision", 0),
      active_window_id: active_window_id,
      windows: windows
    }
  end

  def project_view(_), do: nil

  @doc """
  Returns the currently active window struct from a projected view.
  """
  def active_window(%{windows: windows, active_window_id: active_id}) do
    Enum.find(windows, fn w -> w.id == active_id end) || List.first(windows)
  end

  def active_window(_), do: nil

  @doc "Returns the first block ID in layout order, or nil for an empty tree."
  def first_leaf_id({:leaf, %{id: id}}), do: id
  def first_leaf_id({:split, %{before: b}}), do: first_leaf_id(b)
  def first_leaf_id(_), do: nil

  @doc "Returns all leaf block IDs in a projected tree in layout order."
  def leaf_ids(tree), do: tree |> collect_leaves() |> Enum.map(& &1.id)

  @doc "Returns the focused terminal block ID for a window, falling back to the first terminal."
  def focused_terminal_id(%{focused_block_id: id, terminal_ids: tids})
      when is_binary(id) do
    if id in tids, do: id, else: List.first(tids)
  end

  def focused_terminal_id(%{terminal_ids: [first | _]}), do: first
  def focused_terminal_id(_), do: nil

  @doc "Returns true if `block_id` resides inside any floating layer of the window."
  def floating_block?(%{floating_layers: layers}, block_id) when is_binary(block_id) do
    Enum.any?(layers, &Map.has_key?(&1.blocks, block_id))
  end

  def floating_block?(_, _), do: false

  @doc "Returns true if `block_id` appears anywhere inside a projected layout node."
  def contains_block?({:leaf, %{id: id}}, block_id), do: id == block_id

  def contains_block?({:split, %{before: b, after: a}}, block_id) do
    contains_block?(b, block_id) or contains_block?(a, block_id)
  end

  def contains_block?(_, _), do: false

  @doc """
  Returns true if `block_id` is a terminal block present in the projected view.
  """
  def has_terminal?(%{windows: windows}, block_id) when is_binary(block_id) do
    Enum.any?(windows, fn w -> block_id in w.terminal_ids end)
  end

  def has_terminal?(_, _), do: false

  @doc """
  Finds the adjacent block in `direction` (`:left | :right | :up | :down`)
  relative to `block_id` in the projected split tree.
  """
  @spec neighbor_block_id(node_t() | nil, String.t(), :left | :right | :up | :down) ::
          String.t() | nil
  def neighbor_block_id(nil, _block_id, _direction), do: nil

  def neighbor_block_id(tree, block_id, direction)
      when is_binary(block_id) and direction in [:left, :right, :up, :down] do
    rects = layout_rects(tree, {0.0, 0.0, 1.0, 1.0})

    case Enum.find(rects, fn {id, _} -> id == block_id end) do
      nil ->
        nil

      {_, {x, y, w, h}} ->
        cx = x + w / 2
        cy = y + h / 2

        rects
        |> Enum.reject(fn {id, _} -> id == block_id end)
        |> Enum.filter(fn {_, {ox, oy, ow, oh}} ->
          case direction do
            :left -> ox + ow <= x + 0.001 and overlaps?(y, y + h, oy, oy + oh)
            :right -> ox >= x + w - 0.001 and overlaps?(y, y + h, oy, oy + oh)
            :up -> oy + oh <= y + 0.001 and overlaps?(x, x + w, ox, ox + ow)
            :down -> oy >= y + h - 0.001 and overlaps?(x, x + w, ox, ox + ow)
          end
        end)
        |> Enum.min_by(
          fn {_, {ox, oy, ow, oh}} ->
            ocx = ox + ow / 2
            ocy = oy + oh / 2
            (cx - ocx) * (cx - ocx) + (cy - ocy) * (cy - ocy)
          end,
          fn -> nil end
        )
        |> case do
          {id, _} -> id
          nil -> nil
        end
    end
  end

  @doc """
  Finds the innermost split containing `block_id` along with which side
  (`:before` or `:after`) contains it, for keyboard split resizing.
  """
  @spec parent_split(node_t() | nil, String.t()) :: {map(), :before | :after} | nil
  def parent_split(nil, _block_id), do: nil
  def parent_split({:leaf, _}, _block_id), do: nil

  def parent_split({:split, split}, block_id) when is_binary(block_id) do
    cond do
      contains_block?(split.before, block_id) ->
        parent_split(split.before, block_id) || {split, :before}

      contains_block?(split.after, block_id) ->
        parent_split(split.after, block_id) || {split, :after}

      true ->
        nil
    end
  end

  defp layout_rects({:leaf, %{id: id}}, rect), do: [{id, rect}]

  defp layout_rects(
         {:split, %{direction: :horizontal, ratio: r, before: b, after: a}},
         {x, y, w, h}
       ) do
    w1 = w * r
    layout_rects(b, {x, y, w1, h}) ++ layout_rects(a, {x + w1, y, w - w1, h})
  end

  defp layout_rects(
         {:split, %{direction: :vertical, ratio: r, before: b, after: a}},
         {x, y, w, h}
       ) do
    h1 = h * r
    layout_rects(b, {x, y, w, h1}) ++ layout_rects(a, {x, y + h1, w, h - h1})
  end

  defp layout_rects(_, _), do: []

  defp overlaps?(a1, a2, b1, b2), do: min(a2, b2) > max(a1, b1) + 0.001

  # --- Internal Projection ---

  defp project_window(%{"window_id" => window_id} = raw) do
    layers = Map.get(raw, "layers", [])
    tiled_layer = Enum.find(layers, &(Map.get(&1, "kind") in ["tiled", nil]))

    floating_layers =
      layers
      |> Enum.filter(&(Map.get(&1, "kind") not in ["tiled", nil]))
      |> Enum.with_index()
      |> Enum.map(fn {layer, idx} -> project_floating_layer(layer, idx) end)

    floating_count = length(floating_layers)

    blocks_map =
      case tiled_layer do
        %{"blocks" => list} when is_list(list) ->
          Map.new(list, fn b ->
            info = project_block(b)
            {info.id, info}
          end)

        _ ->
          %{}
      end

    all_blocks_map =
      Enum.reduce(floating_layers, blocks_map, fn fl, acc -> Map.merge(acc, fl.blocks) end)

    tree =
      case tiled_layer do
        %{"layout" => layout_map} when is_map(layout_map) ->
          project_node(layout_map, blocks_map)

        _ ->
          nil
      end

    leaves = collect_leaves(tree)

    terminal_ids =
      (leaves |> Enum.filter(& &1.terminal?) |> Enum.map(& &1.id)) ++
        Enum.flat_map(floating_layers, & &1.terminal_ids)

    zoomed_block = Enum.find(leaves, &(&1.id == raw["tiled_zoomed_block_id"]))

    %{
      id: window_id,
      label: non_empty_label(Map.get(raw, "label"), window_id),
      focused_block_id: Map.get(raw, "focused_block_id"),
      tree: if(zoomed_block, do: {:leaf, zoomed_block}, else: tree),
      full_tree: tree,
      tiled_zoomed_block_id: zoomed_block && zoomed_block.id,
      blocks: all_blocks_map,
      terminal_ids: Enum.uniq(terminal_ids),
      floating_layers: floating_layers,
      floating_layer_count: floating_count
    }
  end

  defp project_floating_layer(layer, idx) do
    lid = Map.get(layer, "layer_id") || "layer-#{idx}"
    kind = Map.get(layer, "kind", "floating")
    state = Map.get(layer, "state", "normal")
    bounds = normalize_bounds(Map.get(layer, "bounds"))

    blocks_map =
      case Map.get(layer, "blocks") do
        list when is_list(list) ->
          Map.new(list, fn b ->
            info = project_block(b)
            {info.id, info}
          end)

        _ ->
          %{}
      end

    tree =
      case Map.get(layer, "layout") do
        layout_map when is_map(layout_map) -> project_node(layout_map, blocks_map)
        _ -> nil
      end

    leaves = collect_leaves(tree)
    terminal_ids = leaves |> Enum.filter(& &1.terminal?) |> Enum.map(& &1.id)

    %{
      id: lid,
      kind: kind,
      state: state,
      bounds: bounds,
      tree: tree,
      blocks: blocks_map,
      terminal_ids: terminal_ids
    }
  end

  defp normalize_bounds([x, y, w, h])
       when is_number(x) and is_number(y) and is_number(w) and is_number(h) do
    {
      (x * 1.0) |> max(0.0) |> min(0.9) |> Float.round(4),
      (y * 1.0) |> max(0.0) |> min(0.9) |> Float.round(4),
      (w * 1.0) |> max(0.15) |> min(1.0) |> Float.round(4),
      (h * 1.0) |> max(0.15) |> min(1.0) |> Float.round(4)
    }
  end

  defp normalize_bounds(_), do: {0.15, 0.12, 0.65, 0.65}

  defp project_block(b) do
    id = Map.fetch!(b, "block_id")
    creator = Map.get(b, "creator_name")
    flavor = Map.get(b, "flavor")

    terminal? =
      creator == "com.superlogical.terminal" or
        (is_binary(flavor) and String.starts_with?(flavor, "com.superlogical.terminal"))

    %{
      id: id,
      label: non_empty_label(Map.get(b, "label"), id),
      creator_name: creator,
      flavor: flavor,
      terminal?: terminal?,
      owner: Map.get(b, "owner")
    }
  end

  defp project_node(%{"block_id" => block_id}, blocks_map) when is_binary(block_id) do
    block =
      Map.get(blocks_map, block_id, %{
        id: block_id,
        label: block_id,
        creator_name: nil,
        flavor: nil,
        terminal?: false,
        owner: nil
      })

    {:leaf, block}
  end

  defp project_node(
         %{
           "split" =>
             %{
               "direction" => dir_str,
               "ratio" => ratio,
               "before" => before_raw,
               "after" => after_raw
             } = split
         },
         blocks_map
       ) do
    direction = if dir_str == "vertical", do: :vertical, else: :horizontal
    clamped_ratio = clamp_ratio(ratio)
    before_node = project_node(before_raw, blocks_map)
    after_node = project_node(after_raw, blocks_map)

    {:split,
     %{
       id: Map.get(split, "split_id") || "split-#{:erlang.phash2({before_node, after_node})}",
       direction: direction,
       ratio: clamped_ratio,
       before: before_node,
       after: after_node,
       first_block_id: first_leaf_id(before_node),
       second_block_id: first_leaf_id(after_node)
     }}
  end

  defp project_node(_, _), do: nil

  defp collect_leaves(nil), do: []
  defp collect_leaves({:leaf, block}), do: [block]

  defp collect_leaves({:split, %{before: b, after: a}}) do
    collect_leaves(b) ++ collect_leaves(a)
  end

  defp first_window_id([%{id: id} | _]), do: id
  defp first_window_id(_), do: nil

  defp clamp_ratio(r) when is_number(r), do: r |> max(0.1) |> min(0.9) |> Float.round(4)
  defp clamp_ratio(_), do: 0.5

  defp non_empty_label(label, _fallback) when is_binary(label) and byte_size(label) > 0, do: label
  defp non_empty_label(_, fallback), do: fallback
end
