defmodule RexWeb.WorkspaceControllerTest do
  use ExUnit.Case, async: false

  alias RexWeb.WorkspaceController

  setup do
    Application.put_env(:rex_web, :fake_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:rex_web, :fake_test_pid)
      Application.delete_env(:rex_web, :fake_terminal_cwd)
      Application.delete_env(:rex_web, :fake_split_fail_with_cwd)
    end)

    :ok
  end

  test "split_block forwards anchor terminal cwd and falls back if cwd split fails" do
    Application.put_env(:rex_web, :fake_terminal_cwd, "/home/raven/code")

    {:ok, ctrl} =
      WorkspaceController.start_link(backend: RexWeb.RexBackend.Fake, owner_pid: self())

    assert_receive {:fake_client_started, _}
    assert_receive {:workspace_state, %{connection_status: :connected}}

    assert :ok = WorkspaceController.split_block(ctrl, "block:fake-term-1", :vertical)

    assert_receive {:fake_split_block, %{block_id: "block:fake-term-1"}, :vertical,
                    [focus: true, cwd: "/home/raven/code"]}

    Application.put_env(:rex_web, :fake_split_fail_with_cwd, true)
    assert :ok = WorkspaceController.split_block(ctrl, "block:fake-term-1", :horizontal)

    assert_receive {:fake_split_block, %{block_id: "block:fake-term-1"}, :horizontal,
                    [focus: true, cwd: "/home/raven/code"]}

    assert_receive {:fake_split_block, %{block_id: "block:fake-term-1"}, :horizontal,
                    [focus: true]}

    GenServer.stop(ctrl)
  end

  test "SDK.normalize_terminal_pwd decodes OSC 7 file URIs and plain paths" do
    alias RexWeb.RexBackend.SDK

    assert SDK.normalize_terminal_pwd("file://localhost/home/raven/code") == "/home/raven/code"

    assert SDK.normalize_terminal_pwd("file://raven.lan/home/raven/my%20project") ==
             "/home/raven/my project"

    assert SDK.normalize_terminal_pwd("/var/tmp") == "/var/tmp"
    assert SDK.normalize_terminal_pwd("   ") == nil
    assert SDK.normalize_terminal_pwd("file://localhost") == nil
  end

  test "connects, discovers sessions, auto-selects first session, and cleans up on stop" do
    {:ok, ctrl} =
      WorkspaceController.start_link(
        backend: RexWeb.RexBackend.Fake,
        owner_pid: self()
      )

    assert_receive {:fake_client_started, client_pid}

    assert_receive {:workspace_state,
                    %{
                      connection_status: :connected,
                      server_version: %{"rex_version" => "1.0.1-fake"},
                      sessions: [%{id: "session:fake-1"}],
                      selected_session_id: "session:fake-1",
                      view: %{session_id: "session:fake-1", windows: [%{id: "window:fake-1"}]}
                    }}

    assert {:ok, "session:fake-new"} = WorkspaceController.create_session(ctrl, "new")
    assert_receive {:workspace_state, %{selected_session_id: "session:fake-new"}}

    assert :ok = WorkspaceController.create_window(ctrl, "tab-2")
    assert_receive {:workspace_state, %{selected_session_id: "session:fake-new"}}

    assert :ok = WorkspaceController.split_block(ctrl, "block:fake-term-1", :horizontal)
    assert_receive {:workspace_state, %{selected_session_id: "session:fake-new"}}

    GenServer.stop(ctrl)
    assert_receive {:fake_client_stopped, ^client_pid}
  end

  test "resubscribes after an event gap with a fresh control client and the selected session" do
    {:ok, ctrl} =
      WorkspaceController.start_link(backend: RexWeb.RexBackend.Fake, owner_pid: self())

    assert_receive {:fake_client_started, first}
    assert_receive {:workspace_state, %{connection_status: :connected}}
    ref = :sys.get_state(ctrl).event_ref

    send(ctrl, {:rex_ex, ref, {:error, %{kind: :event_loss}}})
    assert_receive {:fake_client_stopped, ^first}
    assert_receive {:workspace_state, %{connection_status: :disconnected, stale?: true}}
    assert_receive {:fake_client_started, second}, 1_000
    refute second == first

    assert_receive {:workspace_state,
                    %{connection_status: :connected, selected_session_id: "session:fake-1"}}

    refute :sys.get_state(ctrl).event_ref == ref
    GenServer.stop(ctrl)
  end

  defmodule PaneMoveBackend do
    defdelegate start_client(opts), to: RexWeb.RexBackend.Fake
    defdelegate stop_client(client), to: RexWeb.RexBackend.Fake
    defdelegate await_ready(client, opts), to: RexWeb.RexBackend.Fake
    defdelegate server_version(client), to: RexWeb.RexBackend.Fake
    defdelegate list_sessions(client), to: RexWeb.RexBackend.Fake
    defdelegate bind_target(client, sid, bid), to: RexWeb.RexBackend.Fake
    defdelegate ack_event(client, ref, n), to: RexWeb.RexBackend.Fake
    defdelegate unsubscribe_events(client, ref), to: RexWeb.RexBackend.Fake
    defdelegate program_status(client, target), to: RexWeb.RexBackend.Fake

    defp notify(msg) do
      if pid = :persistent_term.get({__MODULE__, :pid}, nil), do: send(pid, msg)
    end

    def session_view(_client, _sid), do: {:ok, :persistent_term.get({__MODULE__, :view})}

    def subscribe_session(client, sid, _opts) do
      {:ok, view} = session_view(client, sid)
      {:ok, make_ref(), %{event_seq: 1, client_id: "c1", view: view}}
    end

    def create_window(_client, _sid, opts) do
      notify({:create_window, opts})

      {:ok,
       %{id: "win-new", blocks: [%{session_id: "session:fake-1", block_id: "blk-placeholder"}]}}
    end

    def move_block(_client, target, anchor, opts) do
      notify({:move_block, target.block_id, anchor.block_id, opts})

      if :persistent_term.get({__MODULE__, :fail_move}, false) do
        {:error, :move_failed}
      else
        {:ok, %{"created_split_id" => "split-1", "revision" => 2}}
      end
    end

    def close_block(_client, target, opts \\ []) do
      notify({:close_block, target.block_id, opts})
      {:ok, 3}
    end

    def close_window(_client, _sid, wid, opts \\ []) do
      notify({:close_window, wid, opts})
      {:ok, 3}
    end

    def focus_block(_client, target) do
      notify({:focus_block, target.block_id})
      {:ok, 4}
    end

    def focus_window(_client, _sid, wid) do
      notify({:focus_window, wid})
      {:ok, 4}
    end

    def move_window(_client, _sid, wid, before_wid) do
      notify({:move_window, wid, before_wid})
      {:ok, 4}
    end
  end

  test "move_block_to_new_window promotes a split pane, rolls back on failure, and handles sole panes" do
    split_view = %{
      "session_id" => "session:fake-1",
      "label" => "main",
      "revision" => 1,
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
                  "label" => "one",
                  "creator_name" => "com.superlogical.terminal"
                },
                %{
                  "block_id" => "blk-2",
                  "label" => "two",
                  "creator_name" => "com.superlogical.terminal"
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
                  "label" => "three",
                  "creator_name" => "com.superlogical.terminal"
                }
              ],
              "layout" => %{"block_id" => "blk-3"}
            }
          ]
        }
      ]
    }

    :persistent_term.put({PaneMoveBackend, :pid}, self())
    :persistent_term.put({PaneMoveBackend, :view}, split_view)
    :persistent_term.put({PaneMoveBackend, :fail_move}, false)

    on_exit(fn ->
      for k <- [:pid, :view, :fail_move], do: :persistent_term.erase({PaneMoveBackend, k})
    end)

    {:ok, ctrl} = WorkspaceController.start_link(backend: PaneMoveBackend, owner_pid: self())
    assert_receive {:workspace_state, %{connection_status: :connected}}

    # 1. Promoting a pane from a split tab creates a new tab, moves the pane, and closes placeholder non-undoably
    assert :ok = WorkspaceController.move_block_to_new_window(ctrl, "blk-2")
    assert_receive {:create_window, [focus: true]}

    assert_receive {:move_block, "blk-2", "blk-placeholder",
                    [direction: :horizontal, side: :after, ratio: 0.5]}

    assert_receive {:close_block, "blk-placeholder", [undoable: false]}
    assert_receive {:focus_block, "blk-2"}

    # 2. Moving a pane to another existing tab moves beside its anchor and focuses the destination tab
    assert :ok = WorkspaceController.move_block_to_window(ctrl, "blk-2", "win-2")

    assert_receive {:move_block, "blk-2", "blk-3",
                    [direction: :horizontal, side: :after, ratio: 0.5]}

    assert_receive {:focus_window, "win-2"}
    assert_receive {:focus_block, "blk-2"}

    # 3. Failure during move_block rolls back the newly created window non-undoably
    :persistent_term.put({PaneMoveBackend, :fail_move}, true)
    assert {:error, "move_failed"} = WorkspaceController.move_block_to_new_window(ctrl, "blk-2")
    assert_receive {:create_window, [focus: true]}
    assert_receive {:move_block, "blk-2", "blk-placeholder", _}
    assert_receive {:close_window, "win-new", [undoable: false]}

    # 4. Promoting a tab's sole pane when already the last tab is a no-op (no throwaway window created)
    :persistent_term.put({PaneMoveBackend, :fail_move}, false)
    assert :ok = WorkspaceController.move_block_to_new_window(ctrl, "blk-3")
    refute_receive {:create_window, _}, 50

    GenServer.stop(ctrl)
  end
end
