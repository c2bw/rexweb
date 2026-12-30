defmodule RexWeb.ActivityBridgeDeepLinkTest do
  use ExUnit.Case, async: true

  alias RexWeb.Actions.{Context, RexBridge}
  alias RexWeb.Activity.Reducer
  alias RexWeb.DeepLink

  defmodule StubCtrl do
    def create_window(_, _), do: :ok
  end

  test "M17 Activity.Reducer tracks real status transitions, marks stale on gap, and redacts notifications" do
    idx =
      Reducer.new()
      |> Reducer.put_record("local", "s1", "b1", "root", %{
        state: "working",
        summary: "compiling",
        seq: 1
      })
      |> Reducer.put_record("local", "s1", "b2", "root", %{
        state: "blocked",
        summary: "waiting",
        seq: 1
      })
      |> Reducer.put_record("local", "s2", "b3", "root", %{state: "done", summary: "ok", seq: 2})

    assert Reducer.counts(idx) == %{working: 1, attention: 1, finished: 1}

    # Out-of-order older seq is ignored
    idx = Reducer.put_record(idx, "local", "s2", "b3", "root", %{state: "working", seq: 1})
    assert Reducer.counts(idx) == %{working: 1, attention: 1, finished: 1}

    # Mark read & toggle mute
    key = {"local", "s1", "b2", "root"}
    idx = idx |> Reducer.mark_read(key) |> Reducer.toggle_mute(key)
    [entry] = Reducer.list(idx, group: :attention)
    assert entry.read? == true
    assert entry.muted? == true

    notif = Reducer.redacted_notification(entry)
    assert notif.body =~ "blocked"
    refute notif.body =~ "waiting"

    # Gap marks host entries stale so stale working states aren't counted as active
    stale_idx = Reducer.mark_host_stale(idx, "local")
    assert Reducer.counts(stale_idx) == %{working: 0, attention: 0, finished: 0}

    # Real RexEx.ProgramStatus fields (:msg/:title/:updated_at without :seq) extract summaries,
    # enforce timestamp out-of-order rejection, and remove_host prunes muted_keys
    real_idx =
      Reducer.new()
      |> Reducer.put_record("local", "s1", "b1", "claude", %{
        state: "running",
        msg: "Building release",
        updated_at: "2026-02-01T12:00:10Z"
      })
      |> Reducer.put_record("local", "s1", "b1", "claude", %{
        state: "done",
        msg: "Stale older event",
        updated_at: "2026-02-01T12:00:05Z"
      })
      |> Reducer.toggle_mute({"local", "s1", "b1", "claude"})

    [real_entry] = Reducer.list(real_idx)
    assert real_entry.group == :working
    assert real_entry.summary == "Building release"
    assert real_entry.muted? == true

    removed = Reducer.remove_host(real_idx, "local")
    assert removed.entries == %{}
    assert MapSet.size(removed.muted_keys) == 0

    # SDK.normalize_terminal_pwd tolerates unescaped % in OSC-7 file:// URIs
    assert RexWeb.RexBackend.SDK.normalize_terminal_pwd("file://host/tmp/100%done") ==
             "/tmp/100%done"
  end

  test "Activity.Reducer.session_statuses/2 aggregates highest non-stale status per session on host" do
    idx =
      Reducer.new()
      |> Reducer.put_record("local", "s1", "b1", "agent", %{
        state: "working",
        seq: 1,
        updated_at: "2026-01-01T00:00:01Z"
      })
      |> Reducer.put_record("local", "s1", "b2", "agent", %{
        state: "blocked",
        seq: 1,
        updated_at: "2026-01-01T00:00:01Z"
      })
      |> Reducer.put_record("local", "s2", "b3", "old", %{
        state: "working",
        seq: 1,
        updated_at: "2026-01-01T00:00:01Z"
      })
      |> Reducer.put_record("local", "s2", "b3", "new", %{
        state: "done",
        seq: 1,
        updated_at: "2026-01-01T00:00:02Z"
      })
      |> Reducer.put_record("remote", "s1", "b9", "agent", %{
        state: "error",
        seq: 1,
        updated_at: "2026-01-01T00:00:03Z"
      })

    assert Reducer.session_statuses(idx, "local") == %{"s1" => :blocked, "s2" => :done}
    assert Reducer.session_statuses(idx, "remote") == %{"s1" => :error}

    stale_local = Reducer.mark_host_stale(idx, "local")
    assert Reducer.session_statuses(stale_local, "local") == %{}
    assert Reducer.session_statuses(stale_local, "remote") == %{"s1" => :error}
  end

  test "M18 RexBridge maps allowlisted upstream actions, blocks untrusted/native/duplicate events" do
    ctx =
      Context.from_assigns(%{
        session_token: "tok",
        connection_status: :connected,
        stale?: false,
        sessions: [%{id: "s1", label: "main"}],
        selected_session_id: "s1",
        view: %{session_id: "s1", label: "main", revision: 1, active_window_id: "w1", windows: []}
      })

    event = %{source: :rex_client_event, request_id: "req-1", action: "client.tab.new"}

    assert {:ok, %{action_id: "window.create"}, ["req-1"]} =
             RexBridge.handle_upstream_event(event, ctx, self(), [], controller_mod: StubCtrl)

    # Duplicate request ID rejected (no loop)
    assert {:error, :duplicate_request, ["req-1"]} =
             RexBridge.handle_upstream_event(event, ctx, self(), ["req-1"],
               controller_mod: StubCtrl
             )

    # Untrusted terminal APC source rejected
    apc_event = %{source: :terminal_apc, request_id: "req-2", action: "client.tab.new"}

    assert {:error, :untrusted_action_source, []} =
             RexBridge.handle_upstream_event(apc_event, ctx, self(), [], controller_mod: StubCtrl)

    # Native-only / Lua / arbitrary action rejected
    native_event = %{source: :rex_client_event, request_id: "req-3", action: "lua.eval"}

    assert {:error, :unsupported_native_action, ["req-3"]} =
             RexBridge.handle_upstream_event(native_event, ctx, self(), [],
               controller_mod: StubCtrl
             )
  end

  test "M19 DeepLink builds canonical URLs and blocks open redirects" do
    assert DeepLink.build_path("local", "sess:1") == "/hosts/local/sessions/sess%3A1"
    assert DeepLink.build_path("local", "my session") == "/hosts/local/sessions/my%20session"

    assert DeepLink.build_path("local", "s1", "w1", "b1") ==
             "/hosts/local/sessions/s1/windows/w1/panes/b1"

    assert DeepLink.safe_return_to("/hosts/local/sessions/s1") == "/hosts/local/sessions/s1"
    assert DeepLink.safe_return_to("//evil.example/phish") == "/"
    assert DeepLink.safe_return_to("/\t/evil.example/phish") == "/"
    assert DeepLink.safe_return_to("https://evil.example") == "/"
    assert DeepLink.safe_return_to("/foo\r\nSet-Cookie: a=b") == "/"
    assert DeepLink.safe_return_to(nil) == "/"
  end

  defmodule MockActivityBackend do
    def start_client(_opts) do
      case :persistent_term.get({__MODULE__, :mode}, :ok) do
        :fail_connect -> {:error, :econnrefused}
        _ -> {:ok, :mock_client}
      end
    end

    def stop_client(_), do: :ok
    def await_ready(_, _), do: :ok

    def list_sessions(_) do
      {:ok, :persistent_term.get({__MODULE__, :sessions}, [])}
    end

    def session_blocks(_, sid) do
      case :persistent_term.get({__MODULE__, :blocks_mode}, :ok) do
        {:fail_session, ^sid} -> {:error, :timeout}
        _ -> {:ok, Map.get(:persistent_term.get({__MODULE__, :blocks}, %{}), sid, [])}
      end
    end

    def bind_target(_, sid, bid), do: {:ok, {sid, bid}}

    def program_status(_, {sid, bid}) do
      {:ok, Map.get(:persistent_term.get({__MODULE__, :statuses}, %{}), {sid, bid}, %{})}
    end
  end

  test "P1 #1 Activity.Service polls automatically, prunes deleted resources on complete poll, and preserves entries on incomplete poll" do
    :persistent_term.put({MockActivityBackend, :mode}, :ok)
    :persistent_term.put({MockActivityBackend, :blocks_mode}, :ok)
    :persistent_term.put({MockActivityBackend, :sessions}, [%{"session_id" => "unvisited-s1"}])

    :persistent_term.put({MockActivityBackend, :blocks}, %{
      "unvisited-s1" => [%{"block_id" => "b1"}]
    })

    :persistent_term.put({MockActivityBackend, :statuses}, %{
      {"unvisited-s1", "b1"} => %{
        "root" => %{"state" => "working", "summary" => "building", "seq" => 1}
      }
    })

    on_exit(fn ->
      for key <- [:mode, :blocks_mode, :sessions, :blocks, :statuses] do
        :persistent_term.erase({MockActivityBackend, key})
      end
    end)

    Phoenix.PubSub.subscribe(RexWeb.PubSub, RexWeb.Activity.Service.topic())

    {:ok, svc} =
      RexWeb.Activity.Service.start_link(
        name: nil,
        backend: MockActivityBackend,
        poll_interval_ms: 25
      )

    # Automatic periodic polling discovers unvisited session without opening any workspace
    assert_receive {:global_activity_update, %Reducer{} = polled}, 1_000
    assert Reducer.counts(polled) == %{working: 1, attention: 0, finished: 0}
    assert Map.has_key?(polled.entries, {"local", "unvisited-s1", "b1", "root"})

    # Incomplete poll (session_blocks fails) must preserve existing records AND mark them stale
    :persistent_term.put({MockActivityBackend, :blocks_mode}, {:fail_session, "unvisited-s1"})
    assert :ok == RexWeb.Activity.Service.sync_host("local", server: svc)
    snap_incomplete = RexWeb.Activity.Service.snapshot(svc)
    assert Map.has_key?(snap_incomplete.entries, {"local", "unvisited-s1", "b1", "root"})
    assert snap_incomplete.entries[{"local", "unvisited-s1", "b1", "root"}].stale? == true
    assert Reducer.counts(snap_incomplete) == %{working: 0, attention: 0, finished: 0}

    # Host failure marks records stale without dropping them
    :persistent_term.put({MockActivityBackend, :mode}, :fail_connect)
    assert {:error, :econnrefused} == RexWeb.Activity.Service.sync_host("local", server: svc)
    snap_stale = RexWeb.Activity.Service.snapshot(svc)
    assert snap_stale.entries[{"local", "unvisited-s1", "b1", "root"}].stale? == true
    assert Reducer.counts(snap_stale) == %{working: 0, attention: 0, finished: 0}

    # Authoritative complete poll after resource deletion prunes the deleted record
    :persistent_term.put({MockActivityBackend, :mode}, :ok)
    :persistent_term.put({MockActivityBackend, :blocks_mode}, :ok)
    :persistent_term.put({MockActivityBackend, :sessions}, [])
    assert :ok == RexWeb.Activity.Service.sync_host("local", server: svc)
    snap_pruned = RexWeb.Activity.Service.snapshot(svc)
    assert snap_pruned.entries == %{}

    assert {:error, :unknown_host} ==
             RexWeb.Activity.Service.sync_host("nonexistent-host", server: svc)
  end

  test "default polling caps cover 23 sessions with 4 panes each in every poll" do
    sessions = for i <- 1..23, do: "many-s#{i}"
    panes = for sid <- sessions, n <- 1..4, do: {sid, "#{sid}-b#{n}"}

    :persistent_term.put(
      {MockActivityBackend, :sessions},
      Enum.map(sessions, &%{"session_id" => &1})
    )

    :persistent_term.put(
      {MockActivityBackend, :blocks},
      Enum.group_by(panes, &elem(&1, 0), &%{"block_id" => elem(&1, 1)})
    )

    :persistent_term.put(
      {MockActivityBackend, :statuses},
      Map.new(panes, &{&1, %{"root" => %{"state" => "working", "seq" => 1}}})
    )

    on_exit(fn ->
      for key <- [:sessions, :blocks, :statuses],
          do: :persistent_term.erase({MockActivityBackend, key})
    end)

    {:ok, svc} =
      RexWeb.Activity.Service.start_link(
        name: nil,
        backend: MockActivityBackend,
        poll_interval_ms: nil
      )

    for _poll <- 1..3 do
      assert :ok == RexWeb.Activity.Service.sync_host("local", server: svc)
      snap = RexWeb.Activity.Service.snapshot(svc)
      assert Reducer.session_statuses(snap, "local") == Map.new(sessions, &{&1, :working})
      assert Reducer.counts(snap).working == 92
    end
  end

  defmodule SlowActivityBackend do
    def start_client(_opts) do
      case :persistent_term.get({__MODULE__, :mode}, :hang) do
        :hang ->
          send(:persistent_term.get({__MODULE__, :test_pid}), {:poll_worker_started, self()})
          Process.sleep(:infinity)

        :ok ->
          {:ok, :slow_client}
      end
    end

    def stop_client(_), do: :ok
    def await_ready(_, _), do: :ok
    def list_sessions(_), do: {:ok, :persistent_term.get({__MODULE__, :sessions}, [])}

    def session_blocks(_, sid) do
      {:ok, Map.get(:persistent_term.get({__MODULE__, :blocks}, %{}), sid, [])}
    end

    def bind_target(_, sid, bid), do: {:ok, {sid, bid}}

    def program_status(_, {sid, bid}) do
      {:ok, Map.get(:persistent_term.get({__MODULE__, :statuses}, %{}), {sid, bid}, %{})}
    end
  end

  test "beta gate: Activity.Service never blocks snapshot/1 on hung hosts, enforces per-host deadline, marks truncated entries stale, and prunes disabled/removed hosts" do
    :persistent_term.put({SlowActivityBackend, :test_pid}, self())
    :persistent_term.put({SlowActivityBackend, :mode}, :ok)

    :persistent_term.put({SlowActivityBackend, :sessions}, [
      %{"session_id" => "s1"},
      %{"session_id" => "s2"}
    ])

    :persistent_term.put({SlowActivityBackend, :blocks}, %{
      "s1" => [%{"block_id" => "b1"}],
      "s2" => [%{"block_id" => "b2"}]
    })

    :persistent_term.put({SlowActivityBackend, :statuses}, %{
      {"s1", "b1"} => %{"root" => %{"state" => "working", "summary" => "one", "seq" => 1}},
      {"s2", "b2"} => %{"root" => %{"state" => "working", "summary" => "two", "seq" => 1}}
    })

    {:ok, _} =
      RexWeb.HostRegistry.put_profile(%{
        id: "beta-temp-host",
        label: "Beta Temp",
        kind: :local_unix,
        socket_path: "/tmp/beta-temp.sock",
        enabled?: true
      })

    on_exit(fn ->
      _ = RexWeb.HostRegistry.remove_profile("beta-temp-host")

      for k <- [:test_pid, :mode, :sessions, :blocks, :statuses] do
        :persistent_term.erase({SlowActivityBackend, k})
      end
    end)

    # 1. Start with max_sessions_per_host: 2 so both s1 and s2 are polled fresh
    {:ok, svc} =
      RexWeb.Activity.Service.start_link(
        name: nil,
        backend: SlowActivityBackend,
        host_timeout_ms: 80,
        max_concurrency: 2,
        max_sessions_per_host: 2
      )

    assert :ok == RexWeb.Activity.Service.sync_host("beta-temp-host", server: svc)
    snap_full = RexWeb.Activity.Service.snapshot(svc)
    assert Reducer.counts(snap_full) == %{working: 2, attention: 0, finished: 0}

    # 2. Exceeding polling cap (3 sessions > cap 2) keeps s3 unverified and marks unpolled s2 stale
    :persistent_term.put({SlowActivityBackend, :sessions}, [
      %{"session_id" => "s1"},
      %{"session_id" => "s3"},
      %{"session_id" => "s2"}
    ])

    :persistent_term.put({SlowActivityBackend, :blocks}, %{
      "s1" => [%{"block_id" => "b1"}],
      "s3" => [%{"block_id" => "b3"}],
      "s2" => [%{"block_id" => "b2"}]
    })

    :persistent_term.put({SlowActivityBackend, :statuses}, %{
      {"s1", "b1"} => %{"root" => %{"state" => "working", "summary" => "one", "seq" => 2}},
      {"s3", "b3"} => %{"root" => %{"state" => "done", "summary" => "three", "seq" => 1}}
    })

    assert :ok == RexWeb.Activity.Service.sync_host("beta-temp-host", server: svc)
    snap_capped = RexWeb.Activity.Service.snapshot(svc)
    # s2 was beyond the cap: preserved (not falsely deleted) AND marked stale
    assert Map.has_key?(snap_capped.entries, {"beta-temp-host", "s2", "b2", "root"})
    assert snap_capped.entries[{"beta-temp-host", "s2", "b2", "root"}].stale? == true
    # s1 and s3 are fresh
    assert snap_capped.entries[{"beta-temp-host", "s1", "b1", "root"}].stale? == false
    assert snap_capped.entries[{"beta-temp-host", "s3", "b3", "root"}].stale? == false
    assert Reducer.counts(snap_capped) == %{working: 1, attention: 0, finished: 1}

    # 3. Hung host must NEVER block snapshot/1, and must hit per-host deadline & clean up worker
    :persistent_term.put({SlowActivityBackend, :mode}, :hang)

    sync_task =
      Task.async(fn -> RexWeb.Activity.Service.sync_host("beta-temp-host", server: svc) end)

    assert_receive {:poll_worker_started, worker_pid}, 1_000
    worker_mon = Process.monitor(worker_pid)

    # snapshot/1 responds immediately while worker is hung
    {elapsed_us, %Reducer{}} = :timer.tc(fn -> RexWeb.Activity.Service.snapshot(svc) end)
    assert elapsed_us < 50_000

    # Per-host deadline kills hung worker and replies {:error, :timeout}
    assert {:error, :timeout} == Task.await(sync_task, 1_000)
    assert_receive {:DOWN, ^worker_mon, :process, ^worker_pid, _}, 1_000
    snap_timeout = RexWeb.Activity.Service.snapshot(svc)
    assert snap_timeout.entries[{"beta-temp-host", "s1", "b1", "root"}].stale? == true

    # 4. Disabling or removing a host prunes its entries on sync_all
    :ok = RexWeb.HostRegistry.remove_profile("beta-temp-host")
    assert :ok == RexWeb.Activity.Service.sync_all(server: svc)
    snap_removed = RexWeb.Activity.Service.snapshot(svc)
    refute Enum.any?(snap_removed.entries, fn {_k, e} -> e.host_id == "beta-temp-host" end)
  end

  defmodule ControlledActivityBackend do
    def start_client(_opts) do
      case :persistent_term.get({__MODULE__, :gate_pid}, nil) do
        pid when is_pid(pid) ->
          send(pid, {:worker_paused, self()})

          receive do
            :resume -> {:ok, :controlled_client}
          after
            2_000 -> {:error, :timeout}
          end

        nil ->
          {:ok, :controlled_client}
      end
    end

    def stop_client(_), do: :ok
    def await_ready(_, _), do: :ok
    def list_sessions(_), do: {:ok, :persistent_term.get({__MODULE__, :sessions}, [])}

    def session_blocks(_, sid) do
      {:ok, Map.get(:persistent_term.get({__MODULE__, :blocks}, %{}), sid, [])}
    end

    def bind_target(_, sid, bid), do: {:ok, {sid, bid}}

    def program_status(_, {sid, bid}) do
      Process.sleep(:persistent_term.get({__MODULE__, :status_delay_ms}, 0))
      {:ok, Map.get(:persistent_term.get({__MODULE__, :statuses}, %{}), {sid, bid}, %{})}
    end
  end

  defp start_starvation_service(host_id, blocks_by_session, opts) do
    statuses =
      for {sid, bids} <- blocks_by_session, bid <- bids, into: %{} do
        {{sid, bid}, %{"root" => %{"state" => "working", "summary" => bid, "seq" => 1}}}
      end

    put = fn key, value -> :persistent_term.put({ControlledActivityBackend, key}, value) end
    put.(:gate_pid, nil)
    put.(:status_delay_ms, Keyword.get(opts, :status_delay_ms, 0))
    put.(:sessions, for({sid, _} <- blocks_by_session, do: %{"session_id" => sid}))
    put.(:statuses, statuses)

    put.(
      :blocks,
      Map.new(blocks_by_session, fn {sid, bids} ->
        {sid, Enum.map(bids, &%{"block_id" => &1})}
      end)
    )

    {:ok, _} =
      RexWeb.HostRegistry.put_profile(%{
        id: host_id,
        label: host_id,
        kind: :local_unix,
        socket_path: "/tmp/#{host_id}.sock",
        enabled?: true
      })

    on_exit(fn ->
      _ = RexWeb.HostRegistry.remove_profile(host_id)

      for k <- [:gate_pid, :status_delay_ms, :sessions, :blocks, :statuses] do
        :persistent_term.erase({ControlledActivityBackend, k})
      end
    end)

    {:ok, svc} =
      RexWeb.Activity.Service.start_link(
        [name: nil, backend: ControlledActivityBackend] ++ Keyword.delete(opts, :status_delay_ms)
      )

    svc
  end

  # Syncs once and returns the {session_id, block_id} pairs that poll refreshed.
  defp poll_fresh_blocks(svc, host_id) do
    assert :ok == RexWeb.Activity.Service.sync_host(host_id, server: svc)

    for {{^host_id, sid, bid, _}, %{stale?: false}} <-
          RexWeb.Activity.Service.snapshot(svc).entries,
        do: {sid, bid}
  end

  test "Activity.Service resumes from the first session skipped by the pane budget" do
    svc =
      start_starvation_service(
        "budget-host",
        [{"s1", ["a", "b"]}, {"s2", ["c", "d"]}, {"s3", ["e"]}, {"s4", ["f"]}],
        max_blocks_per_poll: 2
      )

    assert Enum.sort(poll_fresh_blocks(svc, "budget-host")) == [{"s1", "a"}, {"s1", "b"}]
    assert Enum.sort(poll_fresh_blocks(svc, "budget-host")) == [{"s2", "c"}, {"s2", "d"}]
    assert Enum.sort(poll_fresh_blocks(svc, "budget-host")) == [{"s3", "e"}, {"s4", "f"}]
    assert Enum.sort(poll_fresh_blocks(svc, "budget-host")) == [{"s1", "a"}, {"s1", "b"}]
  end

  test "Activity.Service does not jump over budget-skipped sessions when the session cap also applies" do
    svc =
      start_starvation_service(
        "budget-cap-host",
        for(n <- 1..4, do: {"s#{n}", ["a", "b"]}),
        max_sessions_per_host: 2,
        max_blocks_per_poll: 2
      )

    polled =
      for _ <- 1..4 do
        svc |> poll_fresh_blocks("budget-cap-host") |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
      end

    assert polled == [["s1"], ["s2"], ["s3"], ["s4"]]
  end

  test "Activity.Service eventually polls every pane when the soft deadline cuts polls short" do
    # At most two 410 ms status reads start before the 800 ms soft deadline.
    svc =
      start_starvation_service(
        "deadline-host",
        [{"s1", ["a", "b", "c"]}, {"s2", ["d"]}],
        host_timeout_ms: 1_000,
        status_delay_ms: 410
      )

    polled = Enum.flat_map(1..4, fn _ -> poll_fresh_blocks(svc, "deadline-host") end)

    assert polled |> Enum.uniq() |> Enum.sort() ==
             [{"s1", "a"}, {"s1", "b"}, {"s1", "c"}, {"s2", "d"}]
  end

  test "v0.1.0: Activity.Service rotates fairly beyond session/block caps and rejects in-flight results from removed/disabled/reconfigured hosts" do
    :persistent_term.put({ControlledActivityBackend, :gate_pid}, nil)

    :persistent_term.put({ControlledActivityBackend, :sessions}, [
      %{"session_id" => "s1"},
      %{"session_id" => "s2"},
      %{"session_id" => "s3"}
    ])

    :persistent_term.put({ControlledActivityBackend, :blocks}, %{
      "s1" => [%{"block_id" => "b1a"}, %{"block_id" => "b1b"}, %{"block_id" => "b1c"}],
      "s2" => [%{"block_id" => "b2"}],
      "s3" => [%{"block_id" => "b3"}]
    })

    :persistent_term.put({ControlledActivityBackend, :statuses}, %{
      {"s1", "b1a"} => %{"root" => %{"state" => "working", "summary" => "a", "seq" => 1}},
      {"s1", "b1b"} => %{"root" => %{"state" => "working", "summary" => "b", "seq" => 1}},
      {"s1", "b1c"} => %{"root" => %{"state" => "blocked", "summary" => "c", "seq" => 1}},
      {"s2", "b2"} => %{"root" => %{"state" => "working", "summary" => "two", "seq" => 1}},
      {"s3", "b3"} => %{"root" => %{"state" => "done", "summary" => "three", "seq" => 1}}
    })

    {:ok, _} =
      RexWeb.HostRegistry.put_profile(%{
        id: "fair-host",
        label: "Fair Host",
        kind: :local_unix,
        socket_path: "/tmp/fair-v1.sock",
        enabled?: true
      })

    on_exit(fn ->
      _ = RexWeb.HostRegistry.remove_profile("fair-host")

      for k <- [:gate_pid, :sessions, :blocks, :statuses] do
        :persistent_term.erase({ControlledActivityBackend, k})
      end
    end)

    {:ok, svc} =
      RexWeb.Activity.Service.start_link(
        name: nil,
        backend: ControlledActivityBackend,
        host_timeout_ms: 2_000,
        max_sessions_per_host: 2,
        max_blocks_per_session: 2
      )

    # Poll 1: covers s1 (b1a, b1b) and s2 (b2); s3 and b1c are beyond cap
    assert :ok == RexWeb.Activity.Service.sync_host("fair-host", server: svc)
    snap1 = RexWeb.Activity.Service.snapshot(svc)
    assert Map.has_key?(snap1.entries, {"fair-host", "s1", "b1a", "root"})
    assert Map.has_key?(snap1.entries, {"fair-host", "s1", "b1b", "root"})
    assert Map.has_key?(snap1.entries, {"fair-host", "s2", "b2", "root"})
    refute Map.has_key?(snap1.entries, {"fair-host", "s3", "b3", "root"})
    refute Map.has_key?(snap1.entries, {"fair-host", "s1", "b1c", "root"})

    # Poll 2: rotates to s3 and s1 (now covering b1c, b1a) so both s3 and b1c are discovered!
    assert :ok == RexWeb.Activity.Service.sync_host("fair-host", server: svc)
    snap2 = RexWeb.Activity.Service.snapshot(svc)
    assert Map.has_key?(snap2.entries, {"fair-host", "s3", "b3", "root"})
    assert snap2.entries[{"fair-host", "s3", "b3", "root"}].stale? == false
    assert Map.has_key?(snap2.entries, {"fair-host", "s1", "b1c", "root"})
    assert snap2.entries[{"fair-host", "s1", "b1c", "root"}].stale? == false

    # In-flight poll result must be rejected if host is reconfigured mid-poll
    :persistent_term.put({ControlledActivityBackend, :gate_pid}, self())

    reconfig_task =
      Task.async(fn -> RexWeb.Activity.Service.sync_host("fair-host", server: svc) end)

    assert_receive {:worker_paused, worker1}, 1_000

    {:ok, _} =
      RexWeb.HostRegistry.put_profile(%{
        id: "fair-host",
        label: "Fair Host v2",
        kind: :local_unix,
        socket_path: "/tmp/fair-v2.sock",
        enabled?: true
      })

    send(worker1, :resume)
    assert {:error, :host_reconfigured} == Task.await(reconfig_task, 1_000)
    assert RexWeb.Activity.Service.snapshot(svc).entries == %{}

    # In-flight poll result must be rejected if host is disabled mid-poll
    disable_task =
      Task.async(fn -> RexWeb.Activity.Service.sync_host("fair-host", server: svc) end)

    assert_receive {:worker_paused, worker2}, 1_000

    {:ok, _} =
      RexWeb.HostRegistry.put_profile(%{
        id: "fair-host",
        label: "Fair Host Disabled",
        kind: :local_unix,
        socket_path: "/tmp/fair-v2.sock",
        enabled?: false
      })

    send(worker2, :resume)
    assert {:error, :host_disabled} == Task.await(disable_task, 1_000)
    assert RexWeb.Activity.Service.snapshot(svc).entries == %{}

    # Re-enable and verify removal mid-poll is also rejected
    {:ok, _} =
      RexWeb.HostRegistry.put_profile(%{
        id: "fair-host",
        label: "Fair Host Re-enabled",
        kind: :local_unix,
        socket_path: "/tmp/fair-v2.sock",
        enabled?: true
      })

    remove_task =
      Task.async(fn -> RexWeb.Activity.Service.sync_host("fair-host", server: svc) end)

    assert_receive {:worker_paused, worker3}, 1_000
    :ok = RexWeb.HostRegistry.remove_profile("fair-host")
    send(worker3, :resume)
    assert {:error, :unknown_host} == Task.await(remove_task, 1_000)
    assert RexWeb.Activity.Service.snapshot(svc).entries == %{}
  end

  test "Activity.Reducer counts and lists at most one effective status per pane across multiple program keys" do
    idx =
      Reducer.new()
      # One Claude pane reporting both root "" (shell command) and "claude" as working
      |> Reducer.put_record("local", "s1", "b1", "", %{
        state: "working",
        summary: "shell command",
        updated_at: "2026-01-01T00:00:01Z"
      })
      |> Reducer.put_record("local", "s1", "b1", "claude", %{
        state: "working",
        summary: "thinking",
        updated_at: "2026-01-01T00:00:02Z"
      })
      # Another pane whose older "working" record was superseded by a newer "done" record
      |> Reducer.put_record("local", "s2", "b2", "old", %{
        state: "working",
        summary: "earlier",
        updated_at: "2026-01-01T00:00:01Z"
      })
      |> Reducer.put_record("local", "s2", "b2", "new", %{
        state: "done",
        summary: "completed",
        updated_at: "2026-01-01T00:00:03Z"
      })
      # Same timestamp tie prefers attention over working
      |> Reducer.put_record("local", "s3", "b3", "", %{
        state: "working",
        updated_at: "2026-01-01T00:00:04Z"
      })
      |> Reducer.put_record("local", "s3", "b3", "claude", %{
        state: "blocked",
        updated_at: "2026-01-01T00:00:04Z"
      })

    assert Reducer.counts(idx) == %{working: 1, attention: 1, finished: 1}

    assert Reducer.counts(idx, exclude_session: {"local", "s1"}) == %{
             working: 0,
             attention: 1,
             finished: 1
           }

    assert [%{block_id: "b1", program_key: "claude"}] = Reducer.list(idx, group: :working)
    assert [%{block_id: "b3", program_key: "claude"}] = Reducer.list(idx, group: :attention)
    assert [%{block_id: "b2", program_key: "new"}] = Reducer.list(idx, group: :finished)
  end

  test "Activity.Reducer.reconcile_session/4 and Activity.Service.sync_session_statuses/5 update live sessions without double-counting transferred blocks" do
    Phoenix.PubSub.subscribe(RexWeb.PubSub, RexWeb.Activity.Service.topic())

    {:ok, %{revision: rev}} = RexWeb.HostRegistry.fetch_enabled("local")

    {:ok, svc} =
      RexWeb.Activity.Service.start_link(
        name: nil,
        backend: MockActivityBackend,
        poll_interval_ms: nil
      )

    # Seed two working panes in s1 and s2
    RexWeb.Activity.Service.sync_session_statuses(
      "local",
      rev,
      "s1",
      %{
        "b1" => %{
          "" => %{"state" => "working", "updated_at" => "2026-01-01T00:00:01Z"},
          "claude" => %{"state" => "working", "updated_at" => "2026-01-01T00:00:02Z"}
        }
      },
      server: svc
    )

    assert_receive {:global_activity_update, snap1}, 1_000
    assert Reducer.counts(snap1) == %{working: 1, attention: 0, finished: 0}

    # Moving b1 into s2 removes the stale s1/b1 entries so b1 is never double-counted
    RexWeb.Activity.Service.sync_session_statuses(
      "local",
      rev,
      "s2",
      %{
        "b1" => %{"claude" => %{"state" => "working", "updated_at" => "2026-01-01T00:00:03Z"}}
      },
      server: svc
    )

    assert_receive {:global_activity_update, snap2}, 1_000
    assert Reducer.counts(snap2) == %{working: 1, attention: 0, finished: 0}
    refute Enum.any?(Map.keys(snap2.entries), fn {_, sid, _, _} -> sid == "s1" end)

    # Stale host revision is ignored
    RexWeb.Activity.Service.sync_session_statuses("local", rev - 1, "s2", %{}, server: svc)

    assert Reducer.counts(RexWeb.Activity.Service.snapshot(svc)) == %{
             working: 1,
             attention: 0,
             finished: 0
           }

    # Transitioning to done updates immediately before any poll
    RexWeb.Activity.Service.sync_session_statuses(
      "local",
      rev,
      "s2",
      %{
        "b1" => %{"claude" => %{"state" => "done", "updated_at" => "2026-01-01T00:00:04Z"}}
      },
      server: svc
    )

    assert_receive {:global_activity_update, snap3}, 1_000
    assert Reducer.counts(snap3) == %{working: 0, attention: 0, finished: 1}
  end

  test "Activity.Reducer sound transition detection fires only on fresh unmuted working -> done/blocked/error" do
    # Initial discovery of done/blocked never emits sounds
    initial =
      Reducer.new()
      |> Reducer.put_record("local", "s1", "b1", "claude", %{
        state: "working",
        seq: 1,
        updated_at: "2026-01-01T00:00:01Z"
      })
      |> Reducer.put_record("local", "s1", "b2", "claude", %{
        state: "working",
        seq: 1,
        updated_at: "2026-01-01T00:00:01Z"
      })
      |> Reducer.put_record("local", "s1", "b3", "claude", %{
        state: "working",
        seq: 1,
        updated_at: "2026-01-01T00:00:01Z"
      })
      |> Reducer.put_record("local", "s1", "b4", "claude", %{
        state: "working",
        seq: 1,
        updated_at: "2026-01-01T00:00:01Z"
      })
      |> Reducer.toggle_mute({"local", "s1", "b4", "claude"})
      |> Reducer.put_record("local", "s1", "b5", "claude", %{
        state: "idle",
        seq: 1,
        updated_at: "2026-01-01T00:00:01Z"
      })

    {groups0, trans0} = Reducer.diff_sound_transitions(%{}, initial)
    assert trans0 == []
    assert groups0[{"local", "b1"}] == :working

    # working -> done, working -> blocked, working -> error all fire (blocked & error share "attention");
    # muted b4 and idle -> done b5 do NOT fire
    updated =
      initial
      |> Reducer.put_record("local", "s1", "b1", "claude", %{
        state: "done",
        seq: 2,
        updated_at: "2026-01-01T00:00:02Z"
      })
      |> Reducer.put_record("local", "s1", "b2", "claude", %{
        state: "blocked",
        seq: 2,
        updated_at: "2026-01-01T00:00:02Z"
      })
      |> Reducer.put_record("local", "s1", "b3", "claude", %{
        state: "error",
        seq: 2,
        updated_at: "2026-01-01T00:00:02Z"
      })
      |> Reducer.put_record("local", "s1", "b4", "claude", %{
        state: "done",
        seq: 2,
        updated_at: "2026-01-01T00:00:02Z"
      })
      |> Reducer.put_record("local", "s1", "b5", "claude", %{
        state: "done",
        seq: 2,
        updated_at: "2026-01-01T00:00:02Z"
      })

    {groups1, trans1} = Reducer.diff_sound_transitions(groups0, updated)
    by_block = Map.new(trans1, &{&1.block_id, &1})

    assert Map.keys(by_block) |> Enum.sort() == ["b1", "b2", "b3"]
    assert by_block["b1"].cue == "done"
    assert by_block["b1"].to_state == "done"
    assert by_block["b2"].cue == "attention"
    assert by_block["b2"].to_state == "blocked"
    assert by_block["b3"].cue == "attention"
    assert by_block["b3"].to_state == "error"

    # Re-diffing the same snapshot emits nothing
    {_groups2, trans2} = Reducer.diff_sound_transitions(groups1, updated)
    assert trans2 == []

    # Stale host recovery does NOT false-fire
    working_again =
      Reducer.new()
      |> Reducer.put_record("remote", "s1", "b9", "codex", %{state: "working", seq: 1})

    groups_w = Reducer.pane_groups(working_again)
    stale = Reducer.mark_host_stale(working_again, "remote")
    {groups_stale, trans_stale} = Reducer.diff_sound_transitions(groups_w, stale)
    assert trans_stale == []
    assert groups_stale == %{}

    recovered_done =
      Reducer.put_record(stale, "remote", "s1", "b9", "codex", %{state: "done", seq: 2})

    {_groups_rec, trans_rec} = Reducer.diff_sound_transitions(groups_stale, recovered_done)
    assert trans_rec == []

    # Active session diff updates baseline immediately so subsequent global broadcast does not duplicate
    session_base = %{{"local", "b1"} => :working}

    {groups_sess, trans_sess} =
      Reducer.diff_session_sound_transitions(session_base, "local", "s1", %{"b1" => :done})

    assert [%{cue: "done", block_id: "b1", to_state: "done"}] = trans_sess

    global_matching =
      Reducer.new()
      |> Reducer.put_record("local", "s1", "b1", "claude", %{state: "done", seq: 2})

    {_groups_after_global, trans_after_global} =
      Reducer.diff_sound_transitions(groups_sess, global_matching)

    assert trans_after_global == []
  end
end
