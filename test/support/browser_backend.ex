defmodule RexWeb.BrowserBackend do
  @moduledoc false
  @behaviour RexWeb.RexBackend

  alias RexWeb.RexBackend.Fake

  @streams_table :rexweb_browser_backend_streams

  defdelegate start_client(opts), to: Fake
  defdelegate await_ready(client, opts), to: Fake
  defdelegate readiness(client, opts), to: Fake
  defdelegate server_version(client), to: Fake
  defdelegate server_status(client), to: Fake
  defdelegate bind_target(client, session, block), to: Fake
  defdelegate terminal_size(client, target), to: Fake
  defdelegate ack_event(client, ref, count), to: Fake
  defdelegate unsubscribe_events(client, ref), to: Fake
  defdelegate ack_stream(subscription, count), to: Fake
  defdelegate program_status(client, target), to: Fake
  defdelegate move_window(client, sid, wid, before), to: Fake
  defdelegate transfer_window(client, sid, wid, dest, opts), to: Fake
  defdelegate rename_block(client, target, label), to: Fake
  defdelegate swap_blocks(client, first, other), to: Fake
  defdelegate move_block(client, target, anchor, opts), to: Fake
  defdelegate float_block(client, target, bounds), to: Fake
  defdelegate resize_layer(client, sid, lid, bounds), to: Fake
  defdelegate set_layer_state(client, sid, lid, mode, opts), to: Fake
  defdelegate raise_layer(client, sid, lid, relative), to: Fake
  defdelegate lower_layer(client, sid, lid, relative), to: Fake
  defdelegate close_layer(client, sid, lid), to: Fake
  defdelegate client_keymap(client), to: Fake
  defdelegate open_forward(client, opts), to: Fake
  defdelegate close_forward(client, forward), to: Fake
  defdelegate download_file(client, target, source, destination, opts), to: Fake

  def start_link do
    sessions =
      Map.new(1..2, fn index ->
        id = "session:fake-#{index}"
        window = new_window("Window 1")

        {id,
         %{
           "session_id" => id,
           "label" => "Fixture #{index}",
           "revision" => 1,
           "active_window_id" => window["window_id"],
           "windows" => [window]
         }}
      end)

    sessions =
      if System.get_env("REXWEB_E2E_SAMPLES") in [nil, ""] do
        sessions
      else
        Enum.reduce([1, 10, 25, 50], sessions, fn count, acc ->
          id = "session:z-benchmark-#{count}"
          {layout, blocks} = benchmark_layout(count, "horizontal")
          layer = %{"kind" => "tiled", "layout" => layout, "blocks" => blocks}

          window =
            new_window("Benchmark")
            |> Map.put("layers", [layer])
            |> Map.put("focused_block_id", hd(blocks)["block_id"])

          Map.put(acc, id, %{
            "session_id" => id,
            "label" => "Benchmark #{count}",
            "revision" => 1,
            "active_window_id" => window["window_id"],
            "windows" => [window]
          })
        end)
      end

    Agent.start_link(
      fn ->
        if :ets.whereis(@streams_table) == :undefined do
          :ets.new(@streams_table, [:named_table, :public, :set, read_concurrency: true])
        end

        {sessions, Enum.sort(Map.keys(sessions))}
      end,
      name: __MODULE__
    )
  end

  def create_session(_client, _opts), do: {:error, :fixture_operation_unavailable}
  def destroy_session(_client, _id), do: {:error, :fixture_operation_unavailable}
  def rename_window(_client, _id, _window, _label), do: {:error, :fixture_operation_unavailable}

  def session_blocks(client, id) do
    {:ok, view} = session_view(client, id)

    {:ok,
     for(
       window <- view["windows"],
       layer <- window["layers"],
       block <- layer["blocks"],
       do: block
     )}
  end

  def list_sessions(_client) do
    {:ok,
     Agent.get(__MODULE__, fn {sessions, order} ->
       Enum.map(order, fn id -> Map.take(Map.fetch!(sessions, id), ["session_id", "label"]) end)
     end)}
  end

  def move_session(_client, id, before_id) do
    Agent.update(__MODULE__, fn {sessions, order} ->
      {before, after_move} = order |> List.delete(id) |> Enum.split_while(&(&1 != before_id))
      {sessions, before ++ [id | after_move]}
    end)
  end

  def session_view(_client, id),
    do: {:ok, Agent.get(__MODULE__, fn {sessions, _order} -> Map.fetch!(sessions, id) end)}

  def subscribe_session(client, id, _opts) do
    {:ok, view} = session_view(client, id)
    {:ok, make_ref(), %{event_seq: 1, client_id: "client:browser", view: view}}
  end

  def rename_session(_client, _id, ""), do: {:error, :empty_fixture_label}

  def rename_session(_client, id, label) do
    update(id, &Map.put(&1, "label", label))
    :ok
  end

  def create_window(_client, id, _opts) do
    window = new_window("Fixture tab")
    window_id = window["window_id"]

    update(id, fn view ->
      view |> Map.update!("windows", &(&1 ++ [window])) |> Map.put("active_window_id", window_id)
    end)

    {:ok, %{"window_id" => window_id}}
  end

  def focus_window(_client, id, window_id) do
    update(id, &Map.put(&1, "active_window_id", window_id))
    {:ok, %{}}
  end

  def close_window(_client, id, window_id) do
    update(
      id,
      &Map.update!(&1, "windows", fn windows ->
        Enum.reject(windows, fn window -> window["window_id"] == window_id end)
      end)
    )

    {:ok, %{}}
  end

  def split_block(_client, %{session_id: id, block_id: bid}, direction, _opts) do
    block = block()
    added = block["block_id"]

    update_window(id, fn window, layer ->
      tree =
        map_leaf(layer["layout"], bid, fn node ->
          %{
            "split" => %{
              "split_id" => unique_id(),
              "before" => node,
              "after" => leaf(added),
              "direction" => to_string(direction),
              "ratio" => 0.5
            }
          }
        end)

      layer = layer |> Map.put("layout", tree) |> Map.update!("blocks", &(&1 ++ [block]))
      {Map.put(window, "focused_block_id", added), layer}
    end)

    {:ok, %{data: %{"block_ids" => [added]}, blocks: []}}
  end

  def resize_split(
        _client,
        %{session_id: id, block_id: first},
        %{block_id: second},
        direction,
        ratio
      ) do
    update_window(id, fn window, layer ->
      layout = change_ratio(layer["layout"], first, second, to_string(direction), ratio)
      {window, Map.put(layer, "layout", layout)}
    end)

    {:ok, %{}}
  end

  def zoom_block(_client, %{session_id: id, block_id: bid}, zoom) when is_boolean(zoom) do
    update_window(id, fn window, layer ->
      {Map.put(window, "tiled_zoomed_block_id", if(zoom, do: bid)), layer}
    end)

    {:ok, %{}}
  end

  def close_block(_client, %{session_id: id, block_id: bid}) do
    update_window(id, fn window, layer ->
      tree = map_leaf(layer["layout"], bid, fn _ -> nil end)

      layer =
        layer
        |> Map.put("layout", tree)
        |> Map.update!("blocks", &Enum.reject(&1, fn block -> block["block_id"] == bid end))

      {Map.put(window, "focused_block_id", first_leaf(tree)), layer}
    end)

    {:ok, %{}}
  end

  def focus_block(_client, %{session_id: id, block_id: bid}) do
    update_window(id, fn window, layer -> {Map.put(window, "focused_block_id", bid), layer} end)
    {:ok, %{}}
  end

  def stop_client(client) do
    if :ets.whereis(@streams_table) != :undefined do
      :ets.delete(@streams_table, client)
    end

    Fake.stop_client(client)
  end

  def unsubscribe_stream({owner, ref} = sub) do
    if :ets.whereis(@streams_table) != :undefined do
      :ets.match_delete(@streams_table, {:_, owner, ref})
    end

    Fake.unsubscribe_stream(sub)
  end

  def subscribe_stream(client, _target, _opts) do
    ref = make_ref()
    :ets.insert(@streams_table, {client, self(), ref})
    snapshot = File.read!(System.fetch_env!("REXWEB_E2E_SNAPSHOT"))
    <<header::binary-size(7), rest::binary>> = snapshot

    send(
      self(),
      {:rex_ex, ref,
       {:ready, %{channel_nonce: 18_446_744_073_709_551_615, starts_at: :beginning}}}
    )

    for part <- [header, rest], do: send(self(), {:rex_ex, ref, {:data, part}})
    {:ok, {self(), ref}}
  end

  def request_size(client, _target, cols, rows, _opts) do
    output =
      "\e_rex1;18446744073709551615;" <>
        Jason.encode!(%{type: "resize", cols: cols, rows: rows}) <> "\e\\"

    emit(client, output)
    {:ok, :resized}
  end

  def write(client, _target, data) do
    if data == "#" and System.get_env("REXWEB_E2E_SAMPLES") not in [nil, ""] do
      emit(
        client,
        :binary.copy("synthetic terminal output 0123456789\r\n", 1_500) <>
          "M7_BURST_END\r\n"
      )
    else
      emit(client, data)
    end

    {:ok, byte_size(data)}
  end

  def paste(client, _target, text) do
    emit(client, text)
    {:ok, :pasted}
  end

  defp benchmark_layout(1, _direction) do
    block = block()
    {leaf(block["block_id"]), [block]}
  end

  defp benchmark_layout(count, direction) do
    child_direction = if direction == "horizontal", do: "vertical", else: "horizontal"
    left_count = div(count, 2)
    {before, left} = benchmark_layout(left_count, child_direction)
    {after_node, right} = benchmark_layout(count - left_count, child_direction)

    {%{
       "split" => %{
         "split_id" => unique_id(),
         "direction" => direction,
         "ratio" => left_count / count,
         "before" => before,
         "after" => after_node
       }
     }, left ++ right}
  end

  defp new_window(label) do
    block = block()
    bid = block["block_id"]
    layer = %{"kind" => "tiled", "blocks" => [block], "layout" => leaf(bid)}

    %{
      "window_id" => "window:#{unique_id()}",
      "label" => label,
      "focused_block_id" => bid,
      "layers" => [layer]
    }
  end

  defp emit(client, data) do
    case :ets.lookup(@streams_table, client) do
      [{^client, owner, ref}] -> send(owner, {:rex_ex, ref, {:data, data}})
      [] -> :ok
    end
  end

  defp unique_id, do: Integer.to_string(System.unique_integer([:positive]))
  defp leaf(id), do: %{"block_id" => id}

  defp block,
    do: %{
      "block_id" => "block:#{unique_id()}",
      "label" => "fixture shell",
      "creator_name" => "com.superlogical.terminal"
    }

  defp update(id, fun) do
    Agent.update(__MODULE__, fn {sessions, order} ->
      sessions =
        Map.update!(sessions, id, fn view ->
          view |> fun.() |> Map.update!("revision", &(&1 + 1))
        end)

      {sessions, order}
    end)
  end

  defp update_window(id, fun) do
    update(id, fn view ->
      Map.update!(view, "windows", fn windows ->
        Enum.map(windows, fn window ->
          if window["window_id"] == view["active_window_id"] do
            {window, layer} = fun.(window, hd(window["layers"]))
            Map.put(window, "layers", [layer])
          else
            window
          end
        end)
      end)
    end)
  end

  defp map_leaf(%{"block_id" => id} = leaf, id, fun), do: fun.(leaf)

  defp map_leaf(%{"split" => split}, id, fun) do
    before = map_leaf(split["before"], id, fun)
    after_node = map_leaf(split["after"], id, fun)

    if before && after_node do
      %{"split" => %{split | "before" => before, "after" => after_node}}
    else
      before || after_node
    end
  end

  defp map_leaf(node, _id, _fun), do: node

  defp first_leaf(%{"split" => %{"before" => before}}), do: first_leaf(before)
  defp first_leaf(%{"block_id" => id}), do: id
  defp first_leaf(nil), do: nil

  defp change_ratio(%{"split" => split}, first, second, direction, ratio) do
    if {first_leaf(split["before"]), first_leaf(split["after"]), split["direction"]} ==
         {first, second, direction} do
      %{"split" => Map.put(split, "ratio", ratio)}
    else
      %{
        "split" => %{
          split
          | "before" => change_ratio(split["before"], first, second, direction, ratio),
            "after" => change_ratio(split["after"], first, second, direction, ratio)
        }
      }
    end
  end

  defp change_ratio(node, _first, _second, _direction, _ratio), do: node

  def undo_close(_client), do: {:error, :not_found}

  def reply_client_event(_client, _call_id, _opts), do: :ok

  def terminal_ports(_client, _target),
    do: {:ok, %{"status" => "ok", "ports" => [], "processes" => []}}

  def terminal_cwd(_client, _target), do: {:ok, nil}
end
