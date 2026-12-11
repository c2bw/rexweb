defmodule RexWeb.WorkspaceControllerTest do
  use ExUnit.Case, async: false

  alias RexWeb.WorkspaceController

  setup do
    Application.put_env(:rex_web, :fake_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:rex_web, :fake_test_pid)
    end)

    :ok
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
end
