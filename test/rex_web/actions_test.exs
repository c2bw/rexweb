defmodule RexWeb.ActionsTest do
  use ExUnit.Case, async: true

  alias RexWeb.Actions.{Context, Dispatcher, Registry}
  alias RexWeb.Layout

  defp sample_context(opts \\ []) do
    raw_view = %{
      "session_id" => "sess-1",
      "label" => "main",
      "revision" => 3,
      "active_window_id" => "win-1",
      "windows" => [
        %{
          "window_id" => "win-1",
          "label" => "tab-1",
          "focused_block_id" => Keyword.get(opts, :focused_block_id, "blk-1"),
          "layers" => [
            %{
              "kind" => "tiled",
              "blocks" => [
                %{
                  "block_id" => "blk-1",
                  "label" => "shell",
                  "creator_name" => "com.superlogical.terminal"
                },
                %{
                  "block_id" => "blk-2",
                  "label" => "notes",
                  "creator_name" => "com.example.notes"
                }
              ],
              "layout" => %{
                "split" => %{
                  "split_id" => "sp-1",
                  "direction" => "horizontal",
                  "ratio" => 0.5,
                  "before" => %{"block_id" => "blk-1"},
                  "after" => %{"block_id" => "blk-2"}
                }
              }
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
                  "label" => "shell-2",
                  "creator_name" => "com.superlogical.terminal"
                }
              ],
              "layout" => %{"block_id" => "blk-3"}
            }
          ]
        }
      ]
    }

    view = if Keyword.get(opts, :with_view, true), do: Layout.project_view(raw_view), else: nil

    Context.from_assigns(%{
      session_token: if(Keyword.get(opts, :authenticated, true), do: "tok-123", else: nil),
      connection_status: Keyword.get(opts, :connection_status, :connected),
      stale?: Keyword.get(opts, :stale?, false),
      sessions: Keyword.get(opts, :sessions, [%{id: "sess-1", label: "main"}]),
      selected_session_id: Keyword.get(opts, :selected_session_id, "sess-1"),
      view: view,
      active_window: Layout.active_window(view)
    })
  end

  defmodule StubController do
    def refresh(_), do: :ok
    def create_session(_, label), do: {:ok, label || "sess-new"}
    def rename_session(_, _sid, _label), do: :ok
    def select_session(_, _sid), do: :ok
    def destroy_session(_, _sid), do: :ok
    def create_window(_, _label), do: :ok
    def focus_window(_, _wid), do: :ok
    def rename_window(_, _wid, _label), do: :ok
    def close_window(_, _wid), do: :ok
    def split_block(_, _bid, _dir), do: :ok
    def focus_block(_, _bid), do: :ok
    def zoom_block(_, _bid, _zoom), do: :ok
    def close_block(_, _bid), do: :ok
  end

  defmodule AmbiguousController do
    def create_window(_, _label), do: {:error, :outcome_unknown}
  end

  test "rejects arbitrary method names, scripts, and unknown action IDs" do
    ctx = sample_context()

    for bad <- ["server.stop", "shell:rm -rf /", "eval(1)", "", nil, "pane.arbitrary"] do
      assert :error == Registry.fetch(bad)

      assert {:error, :unknown_action, _} =
               Dispatcher.dispatch(bad, %{}, ctx, self(), controller_mod: StubController)
    end
  end

  test "rejects unauthenticated dispatch even for valid action IDs" do
    ctx = sample_context(authenticated: false)

    assert {:error, :unauthorized, _} =
             Dispatcher.dispatch("workspace.refresh", %{}, ctx, self(),
               controller_mod: StubController
             )
  end

  test "opens the token usage drawer at any time" do
    for ctx <- [sample_context(), sample_context(connection_status: :disconnected)] do
      assert {:ok, %{ui_effect: {:open_panel, :token_usage}}} =
               Dispatcher.dispatch("workspace.token_usage", %{"panel" => "forwards"}, ctx, self(),
                 controller_mod: StubController
               )

      assert [%{title: "Open Token Usage", group: :workspace, available?: true}] =
               for(
                 %{id: "workspace.token_usage"} = entry <- Registry.list_for_palette(ctx),
                 do: entry
               )
    end
  end

  test "enforces server-side availability regardless of client payload" do
    disconnected = sample_context(connection_status: :disconnected)

    assert {:error, :unavailable, _} =
             Dispatcher.dispatch(
               "pane.split_right",
               %{"block_id" => "blk-1"},
               disconnected,
               self(),
               controller_mod: StubController
             )

    non_terminal_focused = sample_context(focused_block_id: "blk-2")

    assert {:error, :unavailable, "Focused pane is not a terminal"} =
             Dispatcher.dispatch("pane.zoom", %{}, non_terminal_focused, self(),
               controller_mod: StubController
             )
  end

  test "rejects invalid, cross-session, or oversized arguments" do
    ctx = sample_context()

    assert {:error, :invalid_args, _} =
             Dispatcher.dispatch(
               "session.select",
               %{"session_id" => "forged-session"},
               ctx,
               self(),
               controller_mod: StubController
             )

    assert {:error, :invalid_args, _} =
             Dispatcher.dispatch("pane.split_right", %{"block_id" => "blk-2"}, ctx, self(),
               controller_mod: StubController
             )

    long_label = String.duplicate("a", 121)

    assert {:error, :invalid_args, _} =
             Dispatcher.dispatch("session.rename", %{"label" => long_label}, ctx, self(),
               controller_mod: StubController
             )
  end

  test "enforces server-owned destructive confirmation and rejects client-supplied confirmed flags" do
    ctx = sample_context()

    # Crafted client payload with confirmed: true MUST still require server confirmation
    assert {:confirm, action, %{block_id: "blk-1"}} =
             Dispatcher.dispatch("pane.close", %{"confirmed" => true}, ctx, self(),
               controller_mod: StubController
             )

    assert action.id == "pane.close"
    assert action.destructive == true

    # Only server-side confirmed: true option executes the destructive action
    assert {:ok, %{action_id: "pane.close"}} =
             Dispatcher.dispatch("pane.close", %{}, ctx, self(),
               controller_mod: StubController,
               confirmed: true
             )
  end

  test "preserves :outcome_unknown errors without replay" do
    ctx = sample_context()

    assert {:error, :outcome_unknown, msg} =
             Dispatcher.dispatch("window.create", %{}, ctx, self(),
               controller_mod: AmbiguousController
             )

    assert msg =~ "outcome unknown"
  end

  test "fuzzy search and recent ordering work deterministically without storing arguments" do
    ctx = sample_context()
    recents = Dispatcher.record_recent([], "pane.zoom")
    assert recents == ["pane.zoom"]

    entries = Registry.list_for_palette(ctx, "", recents)
    assert hd(entries).id == "pane.zoom"
    assert hd(entries).recent? == true

    split_matches = Registry.list_for_palette(ctx, "splt", [])
    assert Enum.any?(split_matches, &(&1.id == "pane.split_right"))
    assert Enum.any?(split_matches, &(&1.id == "pane.split_down"))
  end
end
