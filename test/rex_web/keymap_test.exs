defmodule RexWeb.KeymapTest do
  use ExUnit.Case, async: true

  alias RexWeb.Actions.Keymap
  alias RexWeb.Layout

  test "default keymap has zero conflicts and contains no browser-reserved shortcuts" do
    defaults = Keymap.defaults()
    assert Keymap.detect_conflicts(defaults) == []

    for b <- defaults do
      refute Keymap.reserved?(b.combo)
    end
  end

  test "validate_override rejects reserved shortcuts, unknown actions, and invalid combos" do
    assert :ok == Keymap.validate_override("Alt+Shift+Q", "pane.zoom")
    assert {:error, :browser_reserved} == Keymap.validate_override("Ctrl+W", "pane.close")
    assert {:error, :browser_reserved} == Keymap.validate_override("ctrl+w", "pane.close")
    assert {:error, :browser_reserved} == Keymap.validate_override("F12", "pane.zoom")
    assert {:error, :prefix_reserved} == Keymap.validate_override("Ctrl+Shift+X", "pane.zoom")
    assert {:error, :invalid_combo} == Keymap.validate_override("a", "pane.zoom")
    assert {:error, :invalid_combo} == Keymap.validate_override("Enter", "pane.zoom")
    assert {:error, :unknown_action} == Keymap.validate_override("Alt+Shift+Q", "shell.exec")
    assert {:error, :invalid_combo} == Keymap.validate_override("", "pane.zoom")
  end

  test "export_json and import_json round-trip cleanly and reject bad payloads" do
    json = Keymap.export_json(Keymap.defaults())
    assert {:ok, imported} = Keymap.import_json(json)
    assert length(imported) == length(Keymap.defaults())

    assert {:error, :invalid_json} == Keymap.import_json("{bad")
    assert {:error, :payload_too_large} == Keymap.import_json(String.duplicate("x", 20_000))

    bad_action =
      Jason.encode!(%{
        "version" => 1,
        "bindings" => [%{"combo" => "Alt+K", "action_id" => "eval.lua", "context" => "workspace"}]
      })

    assert {:error, :unknown_action} == Keymap.import_json(bad_action)
  end

  test "preview_rex_keymap marks known actions verified/partial and native-only unsupported" do
    preview =
      Keymap.preview_rex_keymap(%{
        "bindings" => [
          %{"keys" => ["cmd+shift+p"], "action" => "client.palette.toggle"},
          %{"keys" => ["cmd+f"], "action" => "find.toggle"},
          %{"keys" => ["cmd+q"], "action" => "mac.quit_app"}
        ]
      })

    assert [
             %{web_action: "palette.toggle", status: :verified},
             %{web_action: "pane.search", status: :partial},
             %{web_action: nil, status: :unsupported_native}
           ] = preview
  end

  test "Layout.neighbor_block_id and parent_split resolve directional focus and resize targets" do
    raw = %{
      "session_id" => "s1",
      "active_window_id" => "w1",
      "windows" => [
        %{
          "window_id" => "w1",
          "layers" => [
            %{
              "kind" => "tiled",
              "blocks" => [
                %{"block_id" => "b1", "creator_name" => "com.superlogical.terminal"},
                %{"block_id" => "b2", "creator_name" => "com.superlogical.terminal"},
                %{"block_id" => "b3", "creator_name" => "com.superlogical.terminal"}
              ],
              "layout" => %{
                "split" => %{
                  "split_id" => "sp-root",
                  "direction" => "horizontal",
                  "ratio" => 0.5,
                  "before" => %{"block_id" => "b1"},
                  "after" => %{
                    "split" => %{
                      "split_id" => "sp-right",
                      "direction" => "vertical",
                      "ratio" => 0.5,
                      "before" => %{"block_id" => "b2"},
                      "after" => %{"block_id" => "b3"}
                    }
                  }
                }
              }
            }
          ]
        }
      ]
    }

    tree = Layout.project_view(raw) |> Layout.active_window() |> Map.fetch!(:tree)

    assert Layout.neighbor_block_id(tree, "b1", :right) in ["b2", "b3"]
    assert Layout.neighbor_block_id(tree, "b2", :left) == "b1"
    assert Layout.neighbor_block_id(tree, "b2", :down) == "b3"
    assert Layout.neighbor_block_id(tree, "b3", :up) == "b2"
    assert Layout.neighbor_block_id(tree, "b1", :left) == nil

    assert {%{id: "sp-right", direction: :vertical}, :before} = Layout.parent_split(tree, "b2")
    assert {%{id: "sp-root", direction: :horizontal}, :before} = Layout.parent_split(tree, "b1")
  end
end
