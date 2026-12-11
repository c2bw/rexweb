defmodule RexWeb.LayoutTest do
  use ExUnit.Case, async: true

  alias RexWeb.Layout

  test "projects recursive split layout, non-terminal placeholder, and floating layer count" do
    raw_view = %{
      "session_id" => "session:1",
      "label" => "dev",
      "revision" => 7,
      "active_window_id" => "window:1",
      "windows" => [
        %{
          "window_id" => "window:1",
          "label" => "main",
          "focused_block_id" => "block:t1",
          "layers" => [
            %{
              "layer_id" => "layer:tiled",
              "kind" => "tiled",
              "blocks" => [
                %{
                  "block_id" => "block:t1",
                  "label" => "shell-1",
                  "creator_name" => "com.superlogical.terminal",
                  "flavor" => "com.superlogical.terminal.shell"
                },
                %{
                  "block_id" => "block:other",
                  "label" => "notes",
                  "creator_name" => "com.example.markdown",
                  "flavor" => "com.example.markdown.viewer"
                }
              ],
              "layout" => %{
                "split" => %{
                  "split_id" => "split:root",
                  "direction" => "horizontal",
                  "ratio" => 0.6,
                  "before" => %{"block_id" => "block:t1"},
                  "after" => %{"block_id" => "block:other"}
                }
              }
            },
            %{
              "layer_id" => "layer:float-1",
              "kind" => "floating",
              "blocks" => []
            }
          ]
        }
      ]
    }

    projected = Layout.project_view(raw_view)
    assert projected.session_id == "session:1"
    assert projected.revision == 7
    assert Layout.has_terminal?(projected, "block:t1")
    refute Layout.has_terminal?(projected, "block:other")

    win = Layout.active_window(projected)
    assert win.floating_layer_count == 1
    assert win.terminal_ids == ["block:t1"]

    assert {:split,
            %{
              id: "split:root",
              direction: :horizontal,
              ratio: 0.6,
              first_block_id: "block:t1",
              second_block_id: "block:other",
              before: {:leaf, %{id: "block:t1", terminal?: true}},
              after: {:leaf, %{id: "block:other", terminal?: false}}
            }} = win.tree
  end
end
