defmodule RexWebWeb.WorkspaceLiveSecurityTest do
  use RexWebWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias RexWeb.{Auth, HostRegistry}
  alias RexWeb.Forwards.Manager, as: ForwardManager

  setup do
    password = "lv-sec-password-#{System.unique_integer([:positive])}"
    hash = Auth.hash_password(password)
    prev_hash = Application.get_env(:rex_web, :operator_password_hash)
    Application.put_env(:rex_web, :operator_password_hash, hash)

    on_exit(fn ->
      Application.put_env(:rex_web, :operator_password_hash, prev_hash)
    end)

    %{password: password}
  end

  defp login_conn(conn, password) do
    conn =
      %{conn | host: "127.0.0.1"}
      |> post("/login", %{"username" => "operator", "password" => password})

    %{recycle(conn) | host: "127.0.0.1"}
  end

  defp mount_workspace(conn, password) do
    authed = login_conn(conn, password)
    {:ok, view, _html} = live(authed, "/")
    # Give the WorkspaceController a moment to finish initial fake connect
    _ = :sys.get_state(view.pid)
    Process.sleep(40)
    _ = render(view)
    {view, authed}
  end

  test "workspace without an enabled host offers setup and preserves explicit host errors", %{
    conn: conn,
    password: password
  } do
    {:ok, local} = HostRegistry.fetch("local")
    profile = %{id: local.id, name: local.name, kind: local.kind, socket_path: local.socket_path}

    on_exit(fn ->
      {:ok, _} = HostRegistry.put_profile(Map.put(profile, :enabled?, true))
      :ok = HostRegistry.set_default_host(local.id)
    end)

    {:ok, _} = HostRegistry.put_profile(Map.put(profile, :enabled?, false))
    assert is_nil(HostRegistry.default_host_id())

    {view, authed} = mount_workspace(conn, password)
    assert has_element?(view, "[data-testid='empty-open-hosts-btn']")
    refute has_element?(view, "[data-testid='connection-error']")
    refute render(view) =~ "Resyncing"

    view |> element("[data-testid='empty-open-hosts-btn']") |> render_click()
    assert has_element?(view, "[data-testid='activity-drawer']")

    {:ok, explicit, _html} = live(authed, "/hosts/missing-host/sessions/any-session")
    assert render(explicit) =~ "Requested host &#39;missing-host&#39; is unavailable"
  end

  test "replaying a palette query retains the highlighted command", %{
    conn: conn,
    password: password
  } do
    {view, _} = mount_workspace(conn, password)
    view |> element("#workspace-palette-button") |> render_click()
    render_hook(view, "palette_search", %{"query" => "pane"})
    initial = :sys.get_state(view.pid).socket.assigns.palette_selected_id
    render_hook(view, "palette_move", %{"delta" => 1})
    selected = :sys.get_state(view.pid).socket.assigns.palette_selected_id
    assert is_binary(selected) and selected != initial

    render_hook(view, "palette_search", %{"query" => "pane"})

    assert has_element?(
             view,
             ~s([role="option"][data-selected="true"][id="palette-opt-#{selected}"])
           )
  end

  test "reported agent state updates its pane and tab through change and removal events", %{
    conn: conn,
    password: password
  } do
    {view, _} = mount_workspace(conn, password)

    %{controller: ctrl, selected_session_id: sid, active_window: window} =
      :sys.get_state(view.pid).socket.assigns

    [bid] = window.terminal_ids
    %{event_ref: ref, event_seq: seq} = :sys.get_state(ctrl)
    tab = "[data-testid='tab-agent-status-#{window.id}']"
    pane = "[data-testid='program-status-#{bid}']"
    session_badge = "[data-testid='session-agent-status-#{sid}']"

    refute has_element?(view, pane)
    refute has_element?(view, tab)
    refute has_element?(view, session_badge)

    changes = [
      {"program_status_changed", %{"id" => "", "record" => status_record("idle")}, "Idle"},
      {"program_status_changed", %{"id" => "agent", "record" => status_record("working")},
       "Working"},
      {"program_status_changed", %{"id" => "agent", "record" => status_record("done")}, "Done"},
      {"program_status_removed", %{"ids" => ["agent"]}, "Idle"},
      {"program_status_removed", %{"ids" => [""]}, nil}
    ]

    for {{name, payload, expected}, event_seq} <- Enum.with_index(changes, seq + 1) do
      event = %{
        "type" => "event",
        "seq" => event_seq,
        "payload" => %{
          "type" => "session_event",
          "payload" => %{
            "session_id" => sid,
            "event" => %{
              "type" => "block_event",
              "payload" => %{"block_id" => bid, "name" => name, "payload" => payload}
            }
          }
        }
      }

      send(ctrl, {:rex_ex, ref, {:event, event}})
      _ = :sys.get_state(ctrl)

      if expected do
        assert has_element?(view, pane, expected)
        assert has_element?(view, tab, expected)
        assert has_element?(view, session_badge, expected)
        assert has_element?(view, "#{pane} .rex-working-spinner") == (expected == "Working")
        assert has_element?(view, "#{tab} .rex-working-spinner") == (expected == "Working")

        assert has_element?(view, "#{session_badge} .rex-working-spinner") ==
                 (expected == "Working")
      else
        refute has_element?(view, pane)
        refute has_element?(view, tab)
        refute has_element?(view, session_badge)
      end
    end
  end

  defp status_record(state), do: %{"state" => state, "updated_at" => "2026-01-01T00:00:00Z"}

  test "an Activity poll repairs a missed Done event without accepting an older Working event", %{
    conn: conn,
    password: password
  } do
    {view, _} = mount_workspace(conn, password)

    %{controller: ctrl, selected_session_id: sid, active_window: window} =
      :sys.get_state(view.pid).socket.assigns

    %{event_ref: ref, event_seq: seq, client: client} = :sys.get_state(ctrl)
    [bid] = window.terminal_ids
    tab = "[data-testid='tab-agent-status-#{window.id}']"
    pane = "[data-testid='program-status-#{bid}']"

    working = %RexEx.Event{
      type: "session_event",
      session_id: sid,
      block_id: bid,
      block_event: "program_status_changed",
      seq: seq + 1,
      payload: %{"id" => "", "record" => status_record("working")},
      raw: %{}
    }

    send(ctrl, {:rex_ex, ref, {:event, working}})
    _ = :sys.get_state(ctrl)
    assert has_element?(view, pane, "Working")
    view |> element("[data-testid='open-activity-btn']") |> render_click()

    {:ok, done} =
      RexEx.ProgramStatus.from_map(%{"state" => "done", "updated_at" => "2026-01-01T00:00:01Z"})

    key = {RexWeb.RexBackend.Fake, :program_status, client}
    :persistent_term.put(key, %{"" => done})
    on_exit(fn -> :persistent_term.erase(key) end)

    reducer =
      RexWeb.Activity.Reducer.new()
      |> RexWeb.Activity.Reducer.put_record("local", sid, bid, "", done)

    send(view.pid, {:global_activity_update, reducer})
    _ = :sys.get_state(view.pid)
    _ = :sys.get_state(ctrl)
    assert has_element?(view, pane, "Done")
    assert has_element?(view, tab, "Done")
    assert has_element?(view, "[data-testid='activity-drawer'] span.font-medium", "done")

    send(ctrl, {:rex_ex, ref, {:event, %{working | seq: seq + 2}}})
    _ = :sys.get_state(ctrl)
    assert has_element?(view, pane, "Done")
    assert has_element?(view, tab, "Done")

    :persistent_term.put(key, %{})
    partial = RexWeb.Activity.Reducer.reconcile_host_poll(reducer, "local", [], false)
    send(view.pid, {:global_activity_update, partial})
    _ = :sys.get_state(view.pid)
    _ = :sys.get_state(ctrl)
    assert has_element?(view, pane, "Done")

    complete = RexWeb.Activity.Reducer.reconcile_host_poll(partial, "local", [], true)
    send(view.pid, {:global_activity_update, complete})
    _ = :sys.get_state(view.pid)
    _ = :sys.get_state(ctrl)
    refute has_element?(view, pane)
    refute has_element?(view, tab)
  end

  test "page title reflects working and attention states across all sessions and hosts", %{
    conn: conn,
    password: password
  } do
    {view, _} = mount_workspace(conn, password)

    %{controller: ctrl, selected_session_id: sid, active_window: window} =
      :sys.get_state(view.pid).socket.assigns

    %{event_ref: ref, event_seq: seq} = :sys.get_state(ctrl)
    [bid] = window.terminal_ids

    assert page_title(view) == "RexWeb"

    # Live working status in the active session updates both title and topbar pill immediately
    send_status_event(ctrl, ref, sid, bid, seq + 1, "agent", "working")
    html = render(view)
    assert page_title(view) == "[1] working · RexWeb"
    assert has_element?(view, ~s(#rexweb-workspace[data-page-title="[1] working · RexWeb"]))
    assert html =~ "1 working"
    assert has_element?(view, "[data-testid='topbar-activity-pill'] .rex-working-spinner")

    # Global poll with the same active session + another session/host avoids double counting,
    # even when a single background pane reports multiple program keys (e.g. Claude + shell)
    # or an older working key superseded by a newer done key.
    reducer =
      RexWeb.Activity.Reducer.new()
      |> RexWeb.Activity.Reducer.put_record("local", sid, bid, "agent", status_record("working"))
      |> RexWeb.Activity.Reducer.put_record("local", "other-session", "b-other", "", %{
        "state" => "working",
        "updated_at" => "2026-01-01T00:00:00Z"
      })
      |> RexWeb.Activity.Reducer.put_record("local", "other-session", "b-other", "claude", %{
        "state" => "working",
        "updated_at" => "2026-01-01T00:00:01Z"
      })
      |> RexWeb.Activity.Reducer.put_record("local", "other-session", "b-superseded", "old", %{
        "state" => "working",
        "updated_at" => "2026-01-01T00:00:00Z"
      })
      |> RexWeb.Activity.Reducer.put_record("local", "other-session", "b-superseded", "new", %{
        "state" => "done",
        "updated_at" => "2026-01-01T00:00:02Z"
      })
      |> RexWeb.Activity.Reducer.put_record("remote-host", "s-remote", "b-remote", "agent", %{
        "state" => "done",
        "updated_at" => "2026-01-01T00:00:00Z"
      })

    send(view.pid, {:global_activity_update, reducer})
    html = render(view)
    assert page_title(view) == "[2] working · RexWeb"
    assert html =~ "2 working"

    # Attention (blocked/error) and working states both appear in the title
    with_attention =
      RexWeb.Activity.Reducer.put_record(
        reducer,
        "remote-host",
        "s-remote",
        "b-blocked",
        "agent",
        %{"state" => "blocked", "updated_at" => "2026-01-01T00:00:01Z"}
      )

    send(view.pid, {:global_activity_update, with_attention})
    _ = render(view)
    assert page_title(view) == "[1] attention · [2] working · RexWeb"

    # Active session transitioning to done drops both title and topbar working counts immediately
    send_status_event(ctrl, ref, sid, bid, seq + 2, "agent", "done")
    html = render(view)
    assert page_title(view) == "[1] attention · [1] working · RexWeb"
    assert html =~ "1 working"
    refute html =~ "2 working"

    # Active session transitioning to error increments attention immediately
    send_status_event(ctrl, ref, sid, bid, seq + 3, "agent", "error")
    _ = render(view)
    assert page_title(view) == "[2] attention · [1] working · RexWeb"

    # Clearing background working/attention leaves only the active session's error state
    cleared_bg =
      RexWeb.Activity.Reducer.new()
      |> RexWeb.Activity.Reducer.put_record("remote-host", "s-remote", "b-remote", "agent", %{
        "state" => "done",
        "updated_at" => "2026-01-01T00:00:02Z"
      })

    send(view.pid, {:global_activity_update, cleared_bg})
    _ = render(view)
    assert page_title(view) == "[1] attention · RexWeb"

    # When everything is done/idle, title reverts to default "RexWeb"
    send_status_event(ctrl, ref, sid, bid, seq + 4, "agent", "done")
    _ = render(view)
    assert page_title(view) == "RexWeb"
    assert has_element?(view, ~s(#rexweb-workspace[data-page-title="RexWeb"]))

    send_status_event(ctrl, ref, sid, bid, seq + 5, "agent", "idle")
    _ = render(view)
    assert page_title(view) == "RexWeb"
  end

  test "pushes activity:sound events on working -> done and working -> blocked/error without duplicates",
       %{
         conn: conn,
         password: password
       } do
    {view, _} = mount_workspace(conn, password)

    %{controller: ctrl, selected_session_id: sid, active_window: window} =
      :sys.get_state(view.pid).socket.assigns

    %{event_ref: ref, event_seq: seq} = :sys.get_state(ctrl)
    [bid] = window.terminal_ids

    # Status bar quick toggle and Appearance modal sound controls are rendered
    assert has_element?(view, "[data-testid='pref-sound-quick-toggle']")
    view |> element("[data-testid='open-appearance-btn']") |> render_click()
    assert has_element?(view, "[data-testid='pref-sound-enabled']")
    assert has_element?(view, "[data-testid='pref-sound-on-done']")
    assert has_element?(view, "[data-testid='pref-sound-on-attention']")
    assert has_element?(view, "[data-testid='pref-sound-scope']")
    assert has_element?(view, "[data-testid='pref-sound-preset']")
    assert has_element?(view, "[data-testid='pref-sound-volume']")
    assert has_element?(view, "[data-testid='pref-sound-test-done']")
    assert has_element?(view, "[data-testid='pref-sound-test-attention']")
    view |> element("[data-testid='close-appearance-btn']") |> render_click()

    # Initial transition into working does not emit a sound
    send_status_event(ctrl, ref, sid, bid, seq + 1, "agent", "working")
    _ = render(view)
    refute_push_event(view, "activity:sound", %{})

    # Active pane working -> done emits "done" cue with focused_pane: true
    send_status_event(ctrl, ref, sid, bid, seq + 2, "agent", "done")
    _ = render(view)

    assert_push_event(view, "activity:sound", %{
      transitions: [
        %{
          cue: "done",
          to_state: "done",
          host_id: "local",
          session_id: ^sid,
          block_id: ^bid,
          focused_pane: true
        }
      ]
    })

    # Subsequent global activity snapshot with the same done state does NOT duplicate the sound
    matching_done =
      RexWeb.Activity.Reducer.new()
      |> RexWeb.Activity.Reducer.put_record("local", sid, bid, "agent", %{
        "state" => "done",
        "updated_at" => "2026-01-01T00:00:02Z"
      })

    send(view.pid, {:global_activity_update, matching_done})
    _ = render(view)
    refute_push_event(view, "activity:sound", %{})

    # Non-working transition (done -> error) does NOT emit a sound
    send_status_event(ctrl, ref, sid, bid, seq + 3, "agent", "error")
    _ = render(view)
    refute_push_event(view, "activity:sound", %{})

    # Active pane working -> blocked emits "attention" cue
    send_status_event(ctrl, ref, sid, bid, seq + 4, "agent", "working")
    _ = render(view)
    refute_push_event(view, "activity:sound", %{})

    send_status_event(ctrl, ref, sid, bid, seq + 5, "agent", "blocked")
    _ = render(view)

    assert_push_event(view, "activity:sound", %{
      transitions: [%{cue: "attention", to_state: "blocked", block_id: ^bid, focused_pane: true}]
    })

    # Active pane working -> error emits the same "attention" cue
    send_status_event(ctrl, ref, sid, bid, seq + 6, "agent", "working")
    _ = render(view)
    send_status_event(ctrl, ref, sid, bid, seq + 7, "agent", "error")
    _ = render(view)

    assert_push_event(view, "activity:sound", %{
      transitions: [%{cue: "attention", to_state: "error", block_id: ^bid, focused_pane: true}]
    })

    # Background session working -> done via global activity update emits with focused_pane: false
    bg_working =
      RexWeb.Activity.Reducer.new()
      |> RexWeb.Activity.Reducer.put_record("remote", "s-bg", "b-bg", "claude", %{
        "state" => "working",
        "updated_at" => "2026-01-01T00:00:01Z"
      })

    send(view.pid, {:global_activity_update, bg_working})
    _ = render(view)
    refute_push_event(view, "activity:sound", %{})

    bg_done =
      RexWeb.Activity.Reducer.put_record(bg_working, "remote", "s-bg", "b-bg", "claude", %{
        "state" => "done",
        "updated_at" => "2026-01-01T00:00:02Z"
      })

    send(view.pid, {:global_activity_update, bg_done})
    _ = render(view)

    assert_push_event(view, "activity:sound", %{
      transitions: [
        %{
          cue: "done",
          to_state: "done",
          host_id: "remote",
          session_id: "s-bg",
          block_id: "b-bg",
          focused_pane: false
        }
      ]
    })
  end

  test "highlights newly done badges with data-recent-done until they leave done or expire", %{
    conn: conn,
    password: password
  } do
    previous = Application.get_env(:rex_web, :recent_done_ms)
    Application.put_env(:rex_web, :recent_done_ms, 80)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:rex_web, :recent_done_ms),
        else: Application.put_env(:rex_web, :recent_done_ms, previous)
    end)

    {view, _} = mount_workspace(conn, password)

    %{controller: ctrl, selected_session_id: sid, active_window: window} =
      :sys.get_state(view.pid).socket.assigns

    %{event_ref: ref, event_seq: seq} = :sys.get_state(ctrl)
    [bid] = window.terminal_ids
    pane = "[data-testid='program-status-#{bid}']"
    tab = "[data-testid='tab-agent-status-#{window.id}']"
    session_badge = "[data-testid='session-agent-status-#{sid}']"

    # Going straight to done (not from working) does not trigger the recent-done highlight
    send_status_event(ctrl, ref, sid, bid, seq + 1, "agent", "done")
    _ = render(view)
    assert has_element?(view, pane, "Done")
    refute has_element?(view, "#{pane}[data-recent-done]")
    refute has_element?(view, "#{tab}[data-recent-done]")
    refute has_element?(view, "#{session_badge}[data-recent-done]")

    # Live working -> done triggers data-recent-done on pane, tab, and session badges
    send_status_event(ctrl, ref, sid, bid, seq + 2, "agent", "working")
    _ = render(view)
    send_status_event(ctrl, ref, sid, bid, seq + 3, "agent", "done")
    _ = render(view)
    assert has_element?(view, "#{pane}[data-recent-done]")
    assert has_element?(view, "#{tab}[data-recent-done]")
    assert has_element?(view, "#{session_badge}[data-recent-done]")

    # Leaving done immediately clears the highlight
    send_status_event(ctrl, ref, sid, bid, seq + 4, "agent", "working")
    _ = render(view)
    refute has_element?(view, "#{pane}[data-recent-done]")
    refute has_element?(view, "#{session_badge}[data-recent-done]")

    # Background working -> done highlights the Activity drawer entry and expires via timer
    view |> element("[data-testid='open-activity-btn']") |> render_click()

    bg_working =
      RexWeb.Activity.Reducer.new()
      |> RexWeb.Activity.Reducer.put_record("remote", "s-old", "b-old", "claude", %{
        "state" => "done",
        "updated_at" => "2026-01-01T00:00:01Z"
      })
      |> RexWeb.Activity.Reducer.put_record("remote", "s-bg", "b-bg", "claude", %{
        "state" => "working",
        "updated_at" => "2026-01-01T00:00:01Z"
      })

    send(view.pid, {:global_activity_update, bg_working})
    _ = render(view)

    bg_done =
      RexWeb.Activity.Reducer.put_record(bg_working, "remote", "s-bg", "b-bg", "claude", %{
        "state" => "done",
        "updated_at" => "2026-01-01T00:00:02Z"
      })

    send(view.pid, {:global_activity_update, bg_done})
    _ = render(view)
    assert has_element?(view, "[data-testid='activity-state-b-bg'][data-recent-done]")
    refute has_element?(view, "[data-testid='activity-state-b-old'][data-recent-done]")

    Process.sleep(120)
    _ = :sys.get_state(view.pid)
    refute has_element?(view, "[data-testid='activity-state-b-bg'][data-recent-done]")
  end

  defp send_status_event(ctrl, ref, sid, bid, seq, id, state) do
    event = %RexEx.Event{
      type: "session_event",
      session_id: sid,
      block_id: bid,
      block_event: "program_status_changed",
      seq: seq,
      payload: %{"id" => id, "record" => status_record(state)},
      raw: %{}
    }

    send(ctrl, {:rex_ex, ref, {:event, event}})
    _ = :sys.get_state(ctrl)
  end

  test "P1 #2 crafted destructive LiveView events cannot bypass server-owned confirmation", %{
    conn: conn,
    password: password
  } do
    {view, _conn} = mount_workspace(conn, password)
    state = :sys.get_state(view.pid).socket.assigns
    sid = state.selected_session_id
    wid = state.active_window.id
    [bid | _] = state.active_window.terminal_ids
    initial_session_count = length(state.sessions)

    # Crafted destroy_session must NOT destroy immediately; must open server confirmation dialog
    render_hook(view, "destroy_session", %{"session_id" => sid, "confirmed" => true})
    assert has_element?(view, "[data-testid='action-confirm-dialog']")
    assert length(:sys.get_state(view.pid).socket.assigns.sessions) == initial_session_count
    render_hook(view, "cancel_confirm", %{})
    refute has_element?(view, "[data-testid='action-confirm-dialog']")

    # Crafted close_window must NOT close immediately
    render_hook(view, "close_window", %{"window_id" => wid, "confirmed" => true})
    assert has_element?(view, "[data-testid='action-confirm-dialog']")
    render_hook(view, "cancel_confirm", %{})

    # Crafted close_block must NOT close immediately
    render_hook(view, "close_block", %{"block_id" => bid, "confirmed" => true})
    assert has_element?(view, "[data-testid='action-confirm-dialog']")
    render_hook(view, "cancel_confirm", %{})

    # Crafted dispatch_action with client-supplied confirmed: true must NOT bypass confirmation
    render_hook(view, "dispatch_action", %{
      "action_id" => "pane.close",
      "block_id" => bid,
      "confirmed" => true
    })

    assert has_element?(view, "[data-testid='action-confirm-dialog']")
    assert :sys.get_state(view.pid).socket.assigns.pending_confirm.action.id == "pane.close"

    # Confirming after context changes (new session created) must expire the confirmation
    render_hook(view, "create_session", %{"label" => "second-ctx"})
    Process.sleep(30)
    _ = render(view)
    assert is_nil(:sys.get_state(view.pid).socket.assigns.pending_confirm)
  end

  test "P1 #3 jump_to_activity fails closed on missing/unknown host and switches host cleanly", %{
    conn: conn,
    password: password
  } do
    {view, _conn} = mount_workspace(conn, password)

    # Missing host_id rejected without fallback
    render_hook(view, "jump_to_activity", %{"session_id" => "s1", "block_id" => "b1"})
    assert render(view) =~ "missing host identity"

    # Unknown host rejected without fallback
    render_hook(view, "jump_to_activity", %{
      "host_id" => "ghost-host",
      "session_id" => "s1",
      "block_id" => "b1"
    })

    assert render(view) =~ "host &#39;ghost-host&#39; is unavailable"
    assert :sys.get_state(view.pid).socket.assigns.selected_host_id == "local"
  end

  test "P1 #5 close_loopback_forward preserves cleanup_unknown error and never claims success", %{
    conn: conn,
    password: password
  } do
    {view, _conn} = mount_workspace(conn, password)
    assigns = :sys.get_state(view.pid).socket.assigns
    token = assigns.session_token

    prev_close = Application.get_env(:rex_web, :fake_close_forward_result)

    Application.put_env(
      :rex_web,
      :fake_close_forward_result,
      {:error, %{kind: :cleanup_unknown, outcome: :server_replied}}
    )

    on_exit(fn ->
      if is_nil(prev_close),
        do: Application.delete_env(:rex_web, :fake_close_forward_result),
        else: Application.put_env(:rex_web, :fake_close_forward_result, prev_close)
    end)

    {:ok, fwd} =
      ForwardManager.register_forward(token, %{
        host_id: "local",
        session_id: assigns.selected_session_id,
        listen_port: 14555,
        target_port: 3000
      })

    render_hook(view, "open_panel", %{"panel" => "forwards"})
    render_hook(view, "close_loopback_forward", %{"forward_id" => fwd.id})

    html = render(view)
    assert html =~ "cleanup outcome is unknown"
    refute html =~ "Closed forward #{fwd.id}"

    # Clean up the session forward entry
    ForwardManager.revoke_session(token)
  end

  test "P1 #6 host-switch generation fences stale controller updates and rejects mismatched host grants",
       %{
         conn: conn,
         password: password
       } do
    {:ok, _} =
      HostRegistry.put_profile(%{
        id: "peer",
        label: "Peer",
        kind: :local_unix,
        socket_path: "/tmp/b.sock",
        enabled?: true
      })

    on_exit(fn ->
      _ = HostRegistry.remove_profile("peer")
    end)

    {view, _conn} = mount_workspace(conn, password)
    assert :sys.get_state(view.pid).socket.assigns.selected_host_id == "local"
    assert :sys.get_state(view.pid).socket.assigns.host_generation == 0

    # Switch to peer host -> bumps host_generation to 1
    render_hook(view, "select_host", %{"host_id" => "peer"})
    Process.sleep(40)
    _ = render(view)
    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.selected_host_id == "peer"
    assert assigns.host_generation == 1

    # Inject a stale {:workspace_state, ...} message from host_generation 0 ("local")
    send(
      view.pid,
      {:workspace_state,
       %{
         host_id: "local",
         host_generation: 0,
         connection_status: :connected,
         connection_error: nil,
         server_version: nil,
         sessions: [],
         selected_session_id: "stale-local-session",
         selection_notice: nil,
         view: nil,
         program_statuses: %{},
         stale?: false
       }}
    )

    _ = render(view)
    after_stale = :sys.get_state(view.pid).socket.assigns
    assert after_stale.selected_host_id == "peer"
    assert after_stale.host_generation == 1
    refute after_stale.selected_session_id == "stale-local-session"

    # Mismatched host_id in request_terminal_grant is rejected with host_mismatch
    [bid | _] = after_stale.active_window.terminal_ids
    lv_socket = :sys.get_state(view.pid).socket

    assert {:reply, %{error: "host_mismatch"}, _} =
             RexWebWeb.WorkspaceLive.handle_event(
               "request_terminal_grant",
               %{
                 "host_id" => "local",
                 "session_id" => after_stale.selected_session_id,
                 "block_id" => bid
               },
               lv_socket
             )

    # Matching host_id succeeds and issues a grant scoped to "peer"
    assert {:reply, %{grant: grant, generation: _gen}, _} =
             RexWebWeb.WorkspaceLive.handle_event(
               "request_terminal_grant",
               %{
                 "host_id" => "peer",
                 "session_id" => after_stale.selected_session_id,
                 "block_id" => bid
               },
               lv_socket
             )

    assert is_binary(grant)
  end

  test "beta gate: cross-host deep link preserves full window and pane destinations across host switch",
       %{
         conn: conn,
         password: password
       } do
    {:ok, _} =
      HostRegistry.put_profile(%{
        id: "peer-dl",
        label: "Peer DeepLink",
        kind: :local_unix,
        socket_path: "/tmp/peer-dl.sock",
        enabled?: true
      })

    on_exit(fn ->
      _ = HostRegistry.remove_profile("peer-dl")
    end)

    authed = login_conn(conn, password)

    # Navigate directly to a cross-host deep link targeting a specific window and pane
    {:ok, view, _html} =
      live(
        authed,
        "/hosts/peer-dl/sessions/session:fake-1/windows/window:fake-1/panes/block:fake-term-1"
      )

    Process.sleep(50)
    _ = render(view)
    assigns = :sys.get_state(view.pid).socket.assigns
    assert assigns.selected_host_id == "peer-dl"
    assert assigns.selected_session_id == "session:fake-1"
    assert assigns.active_window.id == "window:fake-1"
    assert assigns.active_window.focused_block_id == "block:fake-term-1"
    assert is_nil(assigns.pending_focus_block)
    assert is_nil(assigns.error_banner)

    # Cross-host deep link to a missing window surfaces an explicit error instead of silent fallback
    {:ok, view2, _html} =
      live(
        authed,
        "/hosts/peer-dl/sessions/session:fake-1/windows/window:missing-99/panes/block:fake-term-1"
      )

    Process.sleep(50)
    html2 = render(view2)
    assert html2 =~ "Target window &#39;window:missing-99&#39; is no longer available"
  end

  test "v0.1.0 rex_ex 0.1.2: undo_close action, forwards detected_ports, and RexBridge upstream reply",
       %{
         conn: conn,
         password: password
       } do
    {view, _conn} = mount_workspace(conn, password)

    # Dispatch workspace.undo_close via action dispatcher
    render_hook(view, "dispatch_action", %{"action_id" => "workspace.undo_close"})
    assert is_nil(:sys.get_state(view.pid).socket.assigns.error_banner)

    # Opening forwards panel populates detected_ports list
    render_hook(view, "open_panel", %{"panel" => "forwards"})
    assert is_list(:sys.get_state(view.pid).socket.assigns.detected_ports)

    # Upstream client_perform_requested routes through RexBridge with fencing & deduplication
    assigns = :sys.get_state(view.pid).socket.assigns
    ctrl_state = :sys.get_state(assigns.controller)

    envelope = fn data ->
      {:upstream_client_action,
       %{
         host_id: assigns.selected_host_id,
         host_generation: assigns.host_generation,
         client: ctrl_state.client,
         session_id: assigns.selected_session_id,
         data: data
       }}
    end

    send(
      view.pid,
      envelope.(%{"call_id" => "call-allow-1", "action" => "client.tab.new", "args" => %{}})
    )

    send(
      view.pid,
      envelope.(%{"call_id" => "call-deny-1", "action" => "lua.eval", "args" => %{}})
    )

    _ = render(view)
    seen = :sys.get_state(view.pid).socket.assigns.upstream_action_ids
    assert "local:call-allow-1" in seen
    assert "local:call-deny-1" in seen
  end

  test "v0.1.0: upstream client actions are fenced by host/generation/session, apply UI effects, and refuse duplicates",
       %{
         conn: conn,
         password: password
       } do
    {:ok, _} =
      HostRegistry.put_profile(%{
        id: "peer-act",
        label: "Peer Actions",
        kind: :local_unix,
        socket_path: "/tmp/peer-act.sock",
        enabled?: true
      })

    on_exit(fn ->
      _ = HostRegistry.remove_profile("peer-act")
    end)

    {view, _conn} = mount_workspace(conn, password)
    assigns = :sys.get_state(view.pid).socket.assigns
    ctrl = assigns.controller
    ctrl_state = :sys.get_state(ctrl)

    # 1. Verify upstream error semantics mapping
    assert %{code: "not_supported"} =
             RexWeb.Actions.RexBridge.reply_for_error(:unsupported_native_action)

    assert %{code: "internal"} = RexWeb.Actions.RexBridge.reply_for_error(:execution_failed)
    assert %{code: "refused"} = RexWeb.Actions.RexBridge.reply_for_error(:duplicate_request)

    # 2. Unfenced legacy payload is ignored
    send(
      view.pid,
      {:upstream_client_action,
       %{"call_id" => "unfenced-1", "action" => "client.palette.toggle", "args" => %{}}}
    )

    _ = render(view)
    refute :sys.get_state(view.pid).socket.assigns.palette_open

    refute Enum.any?(
             :sys.get_state(view.pid).socket.assigns.upstream_action_ids,
             &String.contains?(&1, "unfenced-1")
           )

    # 3. Stale host_generation / mismatched host_id / mismatched session_id are ignored
    for bad_env <- [
          %{
            host_id: "peer-act",
            host_generation: assigns.host_generation,
            client: ctrl_state.client,
            session_id: assigns.selected_session_id,
            data: %{"call_id" => "bad-host", "action" => "client.palette.toggle", "args" => %{}}
          },
          %{
            host_id: "local",
            host_generation: assigns.host_generation + 99,
            client: ctrl_state.client,
            session_id: assigns.selected_session_id,
            data: %{"call_id" => "bad-gen", "action" => "client.palette.toggle", "args" => %{}}
          },
          %{
            host_id: "local",
            host_generation: assigns.host_generation,
            client: ctrl_state.client,
            session_id: "session:other-ctx",
            data: %{"call_id" => "bad-sess", "action" => "client.palette.toggle", "args" => %{}}
          }
        ] do
      send(view.pid, {:upstream_client_action, bad_env})
    end

    _ = render(view)
    refute :sys.get_state(view.pid).socket.assigns.palette_open
    seen_after_bad = :sys.get_state(view.pid).socket.assigns.upstream_action_ids
    assert seen_after_bad == []

    # 4. Valid UI-effect action applies palette_open: true AND deduplicates repeats
    valid_palette_env = %{
      host_id: "local",
      host_generation: assigns.host_generation,
      client: ctrl_state.client,
      session_id: assigns.selected_session_id,
      data: %{"call_id" => "ui-pal-1", "action" => "client.palette.toggle", "args" => %{}}
    }

    send(view.pid, {:upstream_client_action, valid_palette_env})
    _ = render(view)
    assert :sys.get_state(view.pid).socket.assigns.palette_open == true
    assert "local:ui-pal-1" in :sys.get_state(view.pid).socket.assigns.upstream_action_ids

    # Sending the exact same call_id again is deduplicated (does NOT toggle palette back off)
    send(view.pid, {:upstream_client_action, valid_palette_env})
    _ = render(view)
    assert :sys.get_state(view.pid).socket.assigns.palette_open == true

    # 5. Valid find.toggle UI-effect opens search for the focused block
    send(
      view.pid,
      {:upstream_client_action,
       %{
         host_id: "local",
         host_generation: assigns.host_generation,
         client: ctrl_state.client,
         session_id: assigns.selected_session_id,
         data: %{"call_id" => "ui-find-1", "action" => "find.toggle", "args" => %{}}
       }}
    )

    _ = render(view)
    assert is_binary(:sys.get_state(view.pid).socket.assigns.search_block_id)

    # 6. Switching hosts fences both delayed upstream actions AND delayed controller replies
    old_gen = assigns.host_generation
    old_client = ctrl_state.client

    render_hook(view, "select_host", %{"host_id" => "peer-act"})
    Process.sleep(40)
    _ = render(view)

    after_switch = :sys.get_state(view.pid).socket.assigns
    assert after_switch.selected_host_id == "peer-act"
    assert after_switch.host_generation == old_gen + 1

    # Controller refuses reply fenced to previous host/generation/client
    assert {:error, "stale_host_context"} =
             RexWeb.WorkspaceController.reply_client_event(
               ctrl,
               "ui-pal-1",
               [result: nil],
               host_id: "local",
               host_generation: old_gen,
               client: old_client
             )

    # Delayed action from previous host cannot mutate new host's UI
    render_hook(view, "palette_close", %{})
    refute :sys.get_state(view.pid).socket.assigns.palette_open

    send(
      view.pid,
      {:upstream_client_action,
       %{
         host_id: "local",
         host_generation: old_gen,
         client: old_client,
         session_id: assigns.selected_session_id,
         data: %{
           "call_id" => "delayed-local-1",
           "action" => "client.palette.toggle",
           "args" => %{}
         }
       }}
    )

    _ = render(view)
    refute :sys.get_state(view.pid).socket.assigns.palette_open
    refute "local:delayed-local-1" in :sys.get_state(view.pid).socket.assigns.upstream_action_ids
  end

  test "v0.1.0: custom shortcut editor enforces reserved shortcuts and reorder_window validates IDs",
       %{
         conn: conn,
         password: password
       } do
    {view, _conn} = mount_workspace(conn, password)

    # Reserved browser shortcut Ctrl+W rejected
    render_hook(view, "save_keymap_override", %{
      "action_id" => "window.create",
      "combo" => "Ctrl+W"
    })

    assert :sys.get_state(view.pid).socket.assigns.keymap_error =~ "browser_reserved"
    assert :sys.get_state(view.pid).socket.assigns.keymap_overrides == %{}

    # Valid override accepted and stored
    render_hook(view, "save_keymap_override", %{
      "action_id" => "workspace.undo_close",
      "combo" => "Alt+Shift+U"
    })

    assert :sys.get_state(view.pid).socket.assigns.keymap_overrides == %{
             "workspace.undo_close" => "Alt+Shift+U"
           }

    # Reset restores defaults
    render_hook(view, "reset_keymap_overrides", %{})
    assert :sys.get_state(view.pid).socket.assigns.keymap_overrides == %{}

    # Forged reorder_window rejected cleanly
    render_hook(view, "reorder_window", %{
      "window_id" => "window:forged",
      "before_window_id" => nil
    })

    assert :sys.get_state(view.pid).socket.assigns.error_banner == "Invalid tab reorder target"

    # Forged pane drag-and-drop events rejected cleanly
    render_hook(view, "drop_pane", %{
      "block_id" => "block:forged",
      "target_block_id" => "block:fake-term-1",
      "zone" => "left"
    })

    assert :sys.get_state(view.pid).socket.assigns.error_banner == "Invalid pane drop target"

    render_hook(view, "drop_pane", %{
      "block_id" => "block:fake-term-1",
      "target_block_id" => "block:fake-term-1",
      "zone" => "center"
    })

    assert :sys.get_state(view.pid).socket.assigns.error_banner == "Invalid pane drop target"

    render_hook(view, "move_pane_to_new_window", %{"block_id" => "block:forged"})
    assert :sys.get_state(view.pid).socket.assigns.error_banner == "Invalid pane target"

    render_hook(view, "move_pane_to_window", %{
      "block_id" => "block:fake-term-1",
      "window_id" => "window:forged"
    })

    assert :sys.get_state(view.pid).socket.assigns.error_banner == "Invalid pane drop target"
  end

  test "M28/M30 Settings -> Hosts UI adds/edits/tests/removes hosts without leaking sensitive paths or allowing private keys",
       %{
         conn: conn,
         password: password
       } do
    on_exit(fn ->
      _ = HostRegistry.set_default_host("local")
      _ = HostRegistry.remove_profile("ui-ssh-1")
    end)

    {view, _conn} = mount_workspace(conn, password)
    render_hook(view, "open_panel", %{"panel" => "activity"})
    assert has_element?(view, "[data-testid='activity-drawer']")

    # 1. Test connection on local host displays negotiated Rex version & API revision
    render_hook(view, "test_host_connection", %{"host_id" => "local"})
    render_async(view)
    assert has_element?(view, "[data-testid='host-test-ok-local']")
    assert render(view) =~ "API rev 31"

    # 2. Inline private key rejected with actionable error
    render_hook(view, "open_add_host_form", %{})

    render_hook(view, "save_host_profile", %{
      "host" => %{
        "id" => "ui-ssh-1",
        "name" => "Bad Key Host",
        "kind" => "ssh",
        "ssh_host" => "10.0.0.5",
        "identity_file" => "-----BEGIN OPENSSH PRIVATE KEY-----"
      }
    })

    assert has_element?(view, "[data-testid='hosts-panel-error']")
    assert render(view) =~ "Private keys, passphrases, and passwords cannot be stored"

    # 3. Valid SSH host saved; sensitive server paths are NEVER rendered to browser HTML
    render_hook(view, "save_host_profile", %{
      "host" => %{
        "id" => "ui-ssh-1",
        "name" => "Build SSH",
        "kind" => "ssh",
        "ssh_host" => "build.internal",
        "ssh_user" => "rexop",
        "ssh_port" => "2222",
        "remote_socket_path" => "/run/user/1000/rex/secret-path.sock",
        "identity_file" => "/run/secrets/super_secret_key_path"
      }
    })

    html = render(view)
    assert has_element?(view, "[data-testid='host-item-ui-ssh-1']")
    assert html =~ "Build SSH"
    assert html =~ "rexop@build.internal:2222"
    refute html =~ "super_secret_key_path"
    refute html =~ "secret-path.sock"

    # 4. Editing host keeps server-side identity_file when left blank in browser form
    render_hook(view, "open_edit_host_form", %{"host_id" => "ui-ssh-1"})
    edit_html = render(view)
    refute edit_html =~ "super_secret_key_path"

    render_hook(view, "save_host_profile", %{
      "host" => %{
        "id" => "ui-ssh-1",
        "name" => "Build SSH Renamed",
        "kind" => "ssh",
        "ssh_host" => "build.internal",
        "ssh_user" => "rexop",
        "ssh_port" => "2222",
        "identity_file" => "",
        "remote_socket_path" => ""
      }
    })

    {:ok, saved} = HostRegistry.fetch("ui-ssh-1")
    assert saved.name == "Build SSH Renamed"
    assert saved.identity_file == "/run/secrets/super_secret_key_path"
    assert saved.remote_socket_path == "/run/user/1000/rex/secret-path.sock"

    # 5. Cannot remove default host; removing non-default host succeeds
    render_hook(view, "remove_host_profile", %{"host_id" => "local"})
    assert render(view) =~ "Cannot remove the current default host"

    render_hook(view, "remove_host_profile", %{"host_id" => "ui-ssh-1"})
    refute has_element?(view, "[data-testid='host-item-ui-ssh-1']")
  end

  test "workspace chrome supports collapsible sidebar, zen focus mode, and sidebar host switcher",
       %{conn: conn, password: password} do
    {view, _conn} = mount_workspace(conn, password)

    assert has_element?(view, "[data-testid='sidebar-host-switcher']")
    assert has_element?(view, "[data-testid='toggle-sidebar-btn'][aria-pressed='true']")

    # Collapse and re-expand desktop sidebar
    view |> element("[data-testid='toggle-sidebar-btn']") |> render_click()
    assert has_element?(view, "[data-testid='toggle-sidebar-btn'][aria-pressed='false']")
    assert :sys.get_state(view.pid).socket.assigns.sidebar_collapsed == true

    view |> element("[data-testid='toggle-sidebar-btn']") |> render_click()
    assert :sys.get_state(view.pid).socket.assigns.sidebar_collapsed == false

    # Enter and exit Zen Focus Mode
    view |> element("[data-testid='toggle-zen-btn']") |> render_click()
    assert :sys.get_state(view.pid).socket.assigns.zen_mode == true
    refute has_element?(view, "[data-testid='toggle-sidebar-btn']")
    assert has_element?(view, "[data-testid='exit-zen-btn']")

    view |> element("[data-testid='exit-zen-btn']") |> render_click()
    assert :sys.get_state(view.pid).socket.assigns.zen_mode == false
    assert has_element?(view, "[data-testid='toggle-sidebar-btn']")
  end

  test "malformed or unknown LiveView events do not crash WorkspaceLive", %{
    conn: conn,
    password: password
  } do
    {view, _conn} = mount_workspace(conn, password)
    pid = view.pid

    render_hook(view, "bogus_unknown_event", %{"bad" => 123})
    render_hook(view, "create_loopback_forward", %{"target_port" => 8080, "listen_port" => 9090})
    render_hook(view, "open_edit_host_form", %{"host_id" => 42})
    render_hook(view, "disconnect_ssh_host", %{"host_id" => nil})

    assert Process.alive?(pid)
    assert view.pid == pid
  end

  test "invalid deep-link host displays error banner without disconnecting active host", %{
    conn: conn,
    password: password
  } do
    conn = login_conn(conn, password)
    {:ok, view, html} = live(conn, "/hosts/nonexistent-host/sessions/sess-1")

    assert html =~ "nonexistent-host"
    state = :sys.get_state(view.pid).socket.assigns
    assert state.selected_host_id == "local"
  end

  test "keymap overrides hydrate from client and merge with newly saved overrides", %{
    conn: conn,
    password: password
  } do
    {view, _conn} = mount_workspace(conn, password)

    render_hook(view, "hydrate_keymap_overrides", %{
      "overrides" => %{
        "pane.zoom" => "alt+shift+z",
        "invalid.action" => "Alt+Shift+Q",
        "pane.split_right" => "Ctrl+W"
      }
    })

    state = :sys.get_state(view.pid).socket.assigns
    assert state.keymap_overrides == %{"pane.zoom" => "Alt+Shift+Z"}

    render_hook(view, "save_keymap_override", %{
      "action_id" => "pane.split_right",
      "combo" => "alt+shift+d"
    })

    state = :sys.get_state(view.pid).socket.assigns

    assert state.keymap_overrides == %{
             "pane.zoom" => "Alt+Shift+Z",
             "pane.split_right" => "Alt+Shift+D"
           }
  end

  test "editing an SSH host profile can explicitly clear optional secret paths", %{
    conn: conn,
    password: password
  } do
    {view, _conn} = mount_workspace(conn, password)

    render_hook(view, "open_panel", %{"panel" => "activity"})
    render_hook(view, "open_add_host_form", %{})

    render_hook(view, "save_host_profile", %{
      "host" => %{
        "id" => "ui-ssh-clear",
        "name" => "Clearable SSH",
        "kind" => "ssh",
        "ssh_host" => "clear.internal",
        "ssh_user" => "rexop",
        "ssh_port" => "22",
        "identity_file" => "/run/secrets/clear_me_key",
        "remote_socket_path" => "/run/user/1000/rex/clear_me.sock"
      }
    })

    {:ok, saved} = HostRegistry.fetch("ui-ssh-clear")
    assert saved.identity_file == "/run/secrets/clear_me_key"
    assert saved.remote_socket_path == "/run/user/1000/rex/clear_me.sock"

    render_hook(view, "open_edit_host_form", %{"host_id" => "ui-ssh-clear"})

    render_hook(view, "save_host_profile", %{
      "host" => %{
        "id" => "ui-ssh-clear",
        "name" => "Clearable SSH",
        "kind" => "ssh",
        "ssh_host" => "clear.internal",
        "ssh_user" => "rexop",
        "ssh_port" => "22",
        "identity_file" => "",
        "remote_socket_path" => "",
        "clear_identity_file" => "true",
        "clear_remote_socket_path" => "true"
      }
    })

    {:ok, cleared} = HostRegistry.fetch("ui-ssh-clear")
    assert is_nil(cleared.identity_file)
    assert is_nil(cleared.remote_socket_path)

    :ok = HostRegistry.remove_profile("ui-ssh-clear")
  end
end
