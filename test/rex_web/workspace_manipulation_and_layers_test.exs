defmodule RexWeb.WorkspaceManipulationAndLayersTest do
  use ExUnit.Case, async: true

  alias RexWeb.Actions.{Context, Dispatcher}
  alias RexWeb.Layout

  defp floating_view_raw do
    %{
      "session_id" => "sess-1",
      "label" => "main",
      "revision" => 5,
      "active_window_id" => "win-1",
      "windows" => [
        %{
          "window_id" => "win-1",
          "label" => "tab-1",
          "focused_block_id" => "blk-1",
          "layers" => [
            %{
              "kind" => "tiled",
              "blocks" => [
                %{
                  "block_id" => "blk-1",
                  "label" => "shell-1",
                  "creator_name" => "com.superlogical.terminal"
                },
                %{
                  "block_id" => "blk-2",
                  "label" => "shell-2",
                  "creator_name" => "com.superlogical.terminal"
                }
              ],
              "layout" => %{
                "split" => %{
                  "split_id" => "sp-1",
                  "direction" => "horizontal",
                  "ratio" => 0.35,
                  "before" => %{"block_id" => "blk-1"},
                  "after" => %{"block_id" => "blk-2"}
                }
              }
            },
            %{
              "layer_id" => "layer-float-1",
              "kind" => "floating",
              "state" => "normal",
              "bounds" => [0.2, 0.15, 0.6, 0.55],
              "blocks" => [
                %{
                  "block_id" => "blk-float-1",
                  "label" => "floating-term",
                  "creator_name" => "com.superlogical.terminal"
                }
              ],
              "layout" => %{"block_id" => "blk-float-1"}
            },
            %{
              "layer_id" => "layer-float-2",
              "kind" => "floating",
              "state" => "minimized",
              "bounds" => [0.1, 0.1, 0.5, 0.5],
              "blocks" => [
                %{
                  "block_id" => "blk-custom-1",
                  "label" => "custom-widget",
                  "creator_name" => "com.example.widget"
                }
              ],
              "layout" => %{"block_id" => "blk-custom-1"}
            }
          ]
        },
        %{
          "window_id" => "win-2",
          "label" => "tab-2",
          "focused_block_id" => "blk-3",
          "layers" => [
            %{
              "kind" => "tiled",
              "blocks" => [
                %{
                  "block_id" => "blk-3",
                  "label" => "shell-3",
                  "creator_name" => "com.superlogical.terminal"
                }
              ],
              "layout" => %{"block_id" => "blk-3"}
            }
          ]
        }
      ]
    }
  end

  defmodule StubCtrl do
    def rename_block(_, bid, label), do: send(self(), {:rename_block, bid, label}) && :ok
    def swap_blocks(_, a, b), do: send(self(), {:swap_blocks, a, b}) && :ok
    def resize_split(_, a, b, dir, r), do: send(self(), {:resize_split, a, b, dir, r}) && :ok
    def move_window(_, wid, before), do: send(self(), {:move_window, wid, before}) && :ok
    def transfer_window(_, wid, dest), do: send(self(), {:transfer_window, wid, dest}) && :ok
    def float_block(_, bid), do: send(self(), {:float_block, bid}) && :ok
  end

  test "projects normal and minimized floating layers while preserving non-terminal blocks" do
    view = Layout.project_view(floating_view_raw())
    win = Layout.active_window(view)

    assert win.floating_layer_count == 2
    assert length(win.floating_layers) == 2
    assert Layout.has_terminal?(view, "blk-float-1")
    refute Layout.has_terminal?(view, "blk-custom-1")
    assert Map.has_key?(win.blocks, "blk-custom-1")

    [fl1, fl2] = win.floating_layers
    assert fl1.id == "layer-float-1"
    assert fl1.state == "normal"
    assert fl1.bounds == {0.2, 0.15, 0.6, 0.55}
    assert fl2.id == "layer-float-2"
    assert fl2.state == "minimized"
  end

  test "dispatches M10 tiled workspace manipulation and M11 float actions safely" do
    view = Layout.project_view(floating_view_raw())

    ctx =
      Context.from_assigns(%{
        session_token: "tok",
        connection_status: :connected,
        stale?: false,
        sessions: [%{id: "sess-1", label: "main"}, %{id: "sess-2", label: "secondary"}],
        selected_session_id: "sess-1",
        view: view,
        active_window: Layout.active_window(view)
      })

    assert {:ok, _} =
             Dispatcher.dispatch("pane.rename", %{"label" => "build"}, ctx, self(),
               controller_mod: StubCtrl
             )

    assert_received {:rename_block, "blk-1", "build"}

    assert {:ok, _} =
             Dispatcher.dispatch("pane.swap_next", %{}, ctx, self(), controller_mod: StubCtrl)

    assert_received {:swap_blocks, "blk-1", "blk-2"}

    assert {:ok, _} =
             Dispatcher.dispatch("pane.balance", %{}, ctx, self(), controller_mod: StubCtrl)

    assert_received {:resize_split, "blk-1", "blk-2", :horizontal, 0.5}

    assert {:ok, _} =
             Dispatcher.dispatch("window.move_right", %{}, ctx, self(), controller_mod: StubCtrl)

    assert_received {:move_window, "win-1", nil}

    assert {:ok, _} =
             Dispatcher.dispatch("window.transfer_next", %{}, ctx, self(),
               controller_mod: StubCtrl
             )

    assert_received {:transfer_window, "win-1", "sess-2"}

    assert {:ok, _} =
             Dispatcher.dispatch("pane.float", %{}, ctx, self(), controller_mod: StubCtrl)

    assert_received {:float_block, "blk-1"}
  end
end
