defmodule RexWeb.TokenUsageServiceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias RexWeb.{FakeTokenFlow, HostRegistry}
  alias RexWeb.TokenUsage.{Secret, Service, Settings, Summary, Usage}

  # Asks nobody. The path of the URL holds the test's pid, which decides about the answer.
  defmodule AskTest do
    def now(settings, opts), do: ask(settings, :now, opts)
    def usage(settings, range, opts), do: ask(settings, range, opts)

    def url(name), do: "http://#{name}/" <> Base.encode16(:erlang.term_to_binary(self()))

    defp ask(settings, kind, _opts) do
      %{host: name, path: "/" <> pid} = URI.parse(settings.url)
      test = pid |> Base.decode16!() |> :erlang.binary_to_term()
      send(test, {:asked, name, kind, self(), System.monotonic_time(:millisecond)})
      receive do: ({:reply, reply} -> if(is_function(reply), do: reply.(settings), else: reply))
    end
  end

  setup do
    {:ok, registry} = HostRegistry.start_link(name: nil, db_path: nil, no_local_host?: true)
    topic = "token_usage_test_#{System.unique_integer([:positive])}"
    :ok = Phoenix.PubSub.subscribe(RexWeb.PubSub, topic)
    %{registry: registry, topic: topic}
  end

  defp start(ctx, opts \\ []) do
    # Long enough for a busy machine, so that a test names each time it depends on.
    defaults = [
      name: nil,
      registry: ctx.registry,
      topic: ctx.topic,
      interval_ms: 60,
      max_interval_ms: 240,
      client_timeout_ms: 2_000,
      broadcast_ms: 20,
      watcher_ms: 20
    ]

    start_supervised!({Service, Keyword.merge(defaults, opts)})
  end

  defp add(ctx, id, url, token \\ String.duplicate("t", 32)) do
    attrs = %{id: id, name: "Host #{id}", kind: :local_unix}
    {:ok, _} = HostRegistry.save_host(attrs, nil, %{url: url, token: token}, ctx.registry)
  end

  defp add_fake(ctx, id, opts \\ []) do
    fake = start_supervised!({FakeTokenFlow, [id: id] ++ opts})
    add(ctx, id, FakeTokenFlow.url(fake), FakeTokenFlow.token(fake))
    fake
  end

  defp now_reply(rates \\ %{"claude" => %{input: 1.0, output: 2.0}}) do
    {:ok,
     %RexWeb.TokenUsage.Now{
       at: System.os_time(:second),
       rates: rates,
       readers: %{"claude" => :ok},
       store: :ok,
       importing?: false
     }}
  end

  defp usage_reply(range) do
    {:ok, usage} =
      range |> FakeTokenFlow.usage() |> Jason.encode!() |> Jason.decode!() |> Usage.cast(range)

    {:ok, usage}
  end

  defp answer(name, kind, reply) do
    assert_receive {:asked, ^name, ^kind, pid, at}, 2_000
    send(pid, {:reply, reply})
    at
  end

  defp count(fake, path) do
    fake |> FakeTokenFlow.requests() |> Enum.count(&String.ends_with?(&1.path, path))
  end

  defp states(service),
    do: Map.new(Service.snapshot(service).hosts, &{&1.id, &1.state})

  defp wait_until(fun, tries \\ 300) do
    cond do
      result = fun.() -> result
      tries == 0 -> flunk("waited too long")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  # Runs until the test ends, and sends what it gets.
  defp drawer(service, range) do
    test = self()

    pid =
      spawn_link(fn ->
        :ok = Service.watch(range, service)
        send(test, {:watching, self()})
        forward(test)
      end)

    assert_receive {:watching, ^pid}, 1_000
    pid
  end

  defp forward(test) do
    receive do
      :close ->
        :ok

      message ->
        send(test, {self(), message})
        forward(test)
    end
  end

  defp close(drawer) do
    ref = Process.monitor(drawer)
    send(drawer, :close)
    assert_receive {:DOWN, ^ref, :process, ^drawer, _}, 1_000
  end

  describe "present rates" do
    test "of all hosts are summed, and shown without URL and token", ctx do
      a = add_fake(ctx, "a")
      add_fake(ctx, "b")
      service = start(ctx)
      assert_receive :token_usage_started

      wait_until(fn -> match?(%{"a" => {:ok, _}, "b" => {:ok, _}}, states(service)) end)
      snapshot = Service.snapshot(service)
      assert %{configured?: true, hosts: [%{id: "a", name: "Host a"}, %{id: "b"}]} = snapshot
      assert_in_delta snapshot.rates.input, 2 * (151.2 + 19.75), 0.001
      assert_in_delta snapshot.rates.output, 2 * (28.5 + 3.5), 0.001

      shown = inspect(snapshot, limit: :infinity)
      refute shown =~ FakeTokenFlow.token(a)
      refute shown =~ "127.0.0.1"

      wait_until(fn -> count(a, "/v1/now") >= 3 end)
      assert_receive {:token_usage_snapshot, %{configured?: true, hosts: [_, _]}}
    end

    test "nothing is configured", ctx do
      service = start(ctx)
      empty = %{configured?: false, rates: nil, hosts: []}
      assert Service.snapshot(service) == empty
      assert_receive {:token_usage_snapshot, ^empty}
    end

    test "a slow host delays no other, and is never asked twice at once", ctx do
      slow = add_fake(ctx, "slow")
      fast = add_fake(ctx, "fast")
      FakeTokenFlow.reply(slow, :all, :hang)
      service = start(ctx, client_timeout_ms: 5_000)
      :ok = Service.watch("1h", service)

      wait_until(fn -> count(fast, "/v1/now") >= 5 and count(fast, "/v1/usage") >= 5 end)
      assert count(slow, "/v1/now") == 1
      assert count(slow, "/v1/usage") == 1
      assert %{"slow" => :pending, "fast" => {:ok, _}} = states(service)
    end

    test "after failures it asks less often, and as usual after a success", ctx do
      add(ctx, "a", AskTest.url("a"))
      service = start(ctx, client: AskTest)

      # The first retry is at the usual time.
      for {reply, wait} <- [
            {{:error, :unreachable}, 60},
            {{:error, :unreachable}, 120},
            {{:error, :timeout}, 240},
            {{:error, :unreachable}, 240},
            {now_reply(), 60},
            {{:error, :unreachable}, 60},
            {{:error, :unreachable}, 120}
          ] do
        before = Process.get(:due_at)
        started = started_after(service, before)
        answer("a", :now, reply)
        due_at = wait_until(fn -> due_at(service) > (before || started) && due_at(service) end)
        assert due_at - started == wait
        assert states(service)["a"] == reply
        Process.put(:due_at, due_at)
      end
    end

    defp due_at(service) do
      [source] = Map.values(:sys.get_state(service).sources)
      source.fetches.now.due_at
    end

    # When the request that runs now was started, which is never before it was due.
    defp started_after(service, due_at) do
      wait_until(fn -> map_size(:sys.get_state(service).jobs) == 1 end)
      [job] = Map.values(:sys.get_state(service).jobs)
      if due_at, do: assert(job.started_at >= due_at)
      job.started_at
    end

    test "the last rate stays for a while, and then there is none instead of zero", ctx do
      add(ctx, "a", AskTest.url("a"))
      service = start(ctx, client: AskTest, max_rate_age_ms: 1_000)
      answer("a", :now, now_reply())
      answer("a", :now, {:error, :timeout})
      wait_until(fn -> states(service)["a"] == {:error, :timeout} end)
      assert Service.snapshot(service).rates == %{input: 1.0, output: 2.0}
      flush()

      # Announced by itself, without any other event: nobody answers the next request.
      assert_receive {:token_usage_snapshot, %{rates: nil, hosts: [%{rates: nil}]}}, 3_000
      assert Service.snapshot(service).rates == nil
    end

    test "is only announced when something visible changed, and not too often", ctx do
      add(ctx, "a", AskTest.url("a"))
      start(ctx, client: AskTest, interval_ms: 10, broadcast_ms: 200)
      assert_receive {:token_usage_snapshot, %{hosts: [%{state: :pending}]}}
      for _ <- 1..5, do: answer("a", :now, now_reply())
      assert_receive {:token_usage_snapshot, %{hosts: [%{state: {:ok, _}}]}}, 1_000

      {:ok, reply} = now_reply()
      for i <- 1..5, do: answer("a", :now, {:ok, %{reply | at: i}})
      refute_receive {:token_usage_snapshot, _}, 250

      changed = &now_reply(%{"claude" => %{input: &1 + 0.0, output: 0.0}})
      started = System.monotonic_time(:millisecond)
      for i <- 1..20, do: answer("a", :now, changed.(i))
      wait_until(fn -> last_snapshot(nil) == 20.0 end)
      elapsed = System.monotonic_time(:millisecond) - started
      assert Process.get(:snapshots) <= div(elapsed, 200) + 1
    end

    defp last_snapshot(rate) do
      receive do
        {:token_usage_snapshot, snapshot} ->
          Process.put(:snapshots, Process.get(:snapshots, 0) + 1)
          last_snapshot(snapshot.rates.input)
      after
        0 -> rate
      end
    end
  end

  describe "hosts with the same URL" do
    test "and token share one request and count once", ctx do
      fake = add_fake(ctx, "a")
      add(ctx, "b", FakeTokenFlow.url(fake), FakeTokenFlow.token(fake))
      service = start(ctx, interval_ms: 60_000)
      :ok = Service.watch("1h", service)

      wait_until(fn -> match?(%{"a" => {:ok, _}, "b" => {:ok, _}}, states(service)) end)
      assert_in_delta Service.snapshot(service).rates.output, 32.0, 0.001

      assert_receive {:token_usage, "1h", %{"a" => %{result: {:ok, usage}}} = by_host}, 1_000
      assert %{same_as: nil} = by_host["a"]
      assert %{same_as: "a", result: {:ok, ^usage}} = by_host["b"]
      assert Summary.combine(by_host, :all).totals == Summary.combine(by_host, "a").totals
      assert length(FakeTokenFlow.requests(fake)) == 2
    end

    test "and another token are asked one after the other, and count once", ctx do
      url = AskTest.url("a")
      add(ctx, "a", url, String.duplicate("a", 32))
      add(ctx, "b", url, String.duplicate("b", 32))
      service = start(ctx, client: AskTest, interval_ms: 60_000)

      assert_receive {:asked, "a", :now, first, _}
      refute_receive {:asked, _, _, _, _}, 100
      send(first, {:reply, now_reply()})
      answer("a", :now, now_reply())
      wait_until(fn -> match?(%{"a" => {:ok, _}, "b" => {:ok, _}}, states(service)) end)
      assert Service.snapshot(service).rates == %{input: 1.0, output: 2.0}
    end
  end

  describe "at most four requests" do
    test "run at once, and dead hosts leave room for live ones", ctx do
      for i <- 1..12, do: add(ctx, "dead#{i}", AskTest.url("dead#{i}"))
      for i <- 1..3, do: add(ctx, "live#{i}", AskTest.url("live#{i}"))
      opts = [client: AskTest, client_timeout_ms: 150, grace_ms: 0, slow_ms: 100]
      service = start(ctx, opts)
      :ok = Service.watch("1h", service)

      # Dead ones never answer. In the first round nobody knows which those are.
      serve(1_500, %{})
      seen = serve(1_500, %{})
      assert Process.get(:most_running) == 4

      for i <- 1..3, kind <- [:now, "1h"] do
        # One every 60 ms would be 25.
        assert Map.get(seen, {"live#{i}", kind}, 0) >= 12, inspect(seen)
      end

      # They still get their turn.
      assert Enum.any?(seen, fn {{name, _}, _} -> name =~ "dead" end)
    end

    test "go to hosts that answer before those that fail, however slow they are", ctx do
      for i <- 1..12, do: add(ctx, "dead#{i}", AskTest.url("dead#{i}"))
      for i <- 1..3, do: add(ctx, "live#{i}", AskTest.url("live#{i}"))
      # Every host counts as slow, so none has a place that is left for quick ones.
      start(ctx, client: AskTest, client_timeout_ms: 150, grace_ms: 0, slow_ms: 0)
      serve(1_500, %{})
      seen = serve(1_500, %{})

      # Taking turns with the dead ones would give each about 3.
      for i <- 1..3, do: assert(Map.get(seen, {"live#{i}", :now}, 0) >= 8, inspect(seen))
      assert Enum.any?(seen, fn {{name, _}, _} -> name =~ "dead" end)
    end

    # Answers the live hosts for this time, and counts the requests of each kind.
    defp serve(ms, seen) when ms > 0 do
      started = System.monotonic_time(:millisecond)

      seen =
        receive do
          {:asked, name, kind, pid, _} ->
            running = [pid | Process.get(:running, [])] |> Enum.filter(&Process.alive?/1)
            Process.put(:running, running)
            Process.put(:most_running, max(Process.get(:most_running, 0), length(running)))
            reply = if kind == :now, do: now_reply(), else: usage_reply(kind)
            if name =~ "live", do: send(pid, {:reply, reply})
            Map.update(seen, {name, kind}, 1, &(&1 + 1))
        after
          ms -> seen
        end

      serve(ms - (System.monotonic_time(:millisecond) - started), seen)
    end

    defp serve(_, seen), do: seen
  end

  describe "a request that goes wrong" do
    test "by a crash counts as unavailable, and the log doesn't show why", ctx do
      token = String.duplicate("s", 32)
      add(ctx, "a", AskTest.url("a"), token)

      log =
        capture_log(fn ->
          service = start(ctx, client: AskTest)

          for crash <- [
                fn settings -> raise "with #{Secret.reveal(settings.token)}" end,
                fn settings -> throw(settings) end,
                fn settings -> exit(settings) end,
                fn settings -> {:ok, settings} end
              ] do
            answer("a", :now, crash)
            wait_until(fn -> states(service)["a"] == {:error, :unavailable} end)
            answer("a", :now, now_reply())
            wait_until(fn -> match?({:ok, _}, states(service)["a"]) end)
          end

          assert_receive {:asked, "a", :now, pid, _}, 1_000
          Process.exit(pid, :kill)
          wait_until(fn -> states(service)["a"] == {:error, :unavailable} end)
          assert Process.alive?(service)
        end)

      for what <- ~w(RuntimeError throw exit CaseClauseError stopped),
          do: assert(log =~ "token_flow of host a crashed (#{what})")

      refute log =~ token
      # Other tests write to this log too, so this looks for the URL of this one.
      refute log =~ AskTest.url("a")
    end

    test "by hanging beyond the client's deadline is killed", ctx do
      add(ctx, "a", AskTest.url("a"))
      service = start(ctx, client: AskTest, client_timeout_ms: 50, grace_ms: 50)
      assert_receive {:asked, "a", :now, pid, _}, 1_000
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, _, _, :killed}, 1_000
      wait_until(fn -> states(service)["a"] == {:error, :timeout} end)
      answer("a", :now, now_reply())
    end

    test "ends with the service", ctx do
      add(ctx, "a", AskTest.url("a"))
      start(ctx, client: AskTest)
      assert_receive {:asked, "a", :now, pid, _}, 1_000
      ref = Process.monitor(pid)
      stop_supervised!(Service)
      assert_receive {:DOWN, ^ref, _, _, _}, 1_000
    end
  end

  describe "changed settings" do
    test "are used at once, and an answer to the old ones is dropped", ctx do
      add(ctx, "a", AskTest.url("old"))
      service = start(ctx, client: AskTest, interval_ms: 60_000)
      assert_receive {:asked, "old", :now, old, _}, 1_000

      add(ctx, "a", AskTest.url("new"))
      assert_receive {:asked, "new", :now, new, _}, 1_000
      send(old, {:reply, now_reply()})
      # Even an answer that was already on its way.
      send(service, {:answer, old, now_reply()})
      refute Process.alive?(old)
      assert states(service) == %{"a" => :pending}
      send(new, {:reply, {:error, :unauthorized}})
      wait_until(fn -> states(service) == %{"a" => {:error, :unauthorized}} end)

      # A new token for the same URL is another case of new settings.
      add(ctx, "a", AskTest.url("new"), String.duplicate("n", 32))
      assert states(service) == %{"a" => :pending}
      answer("new", :now, now_reply())
      wait_until(fn -> match?(%{"a" => {:ok, _}}, states(service)) end)

      # A new name asks for nothing.
      profile = %{id: "a", name: "Renamed", kind: :local_unix}
      {:ok, _} = HostRegistry.put_profile(profile, ctx.registry)
      assert_receive {:token_usage_snapshot, %{hosts: [%{name: "Renamed", state: {:ok, _}}]}}
      refute_received {:asked, _, _, _, _}

      :ok = HostRegistry.put_token_usage("a", %{remove?: true}, ctx.registry)
      assert Service.snapshot(service) == %{configured?: false, rates: nil, hosts: []}
      assert_receive {:token_usage_snapshot, %{configured?: false}}
    end

    test "end the waiting after failures, also when another host has them already", ctx do
      add(ctx, "a", AskTest.url("a"))
      service = start(ctx, client: AskTest, interval_ms: 60_000, max_interval_ms: 60_000)
      answer("a", :now, {:error, :unreachable})
      wait_until(fn -> states(service)["a"] == {:error, :unreachable} end)
      add(ctx, "b", AskTest.url("a"))
      answer("a", :now, now_reply())
      wait_until(fn -> match?(%{"a" => {:ok, _}, "b" => {:ok, _}}, states(service)) end)
    end

    test "reach watchers too", ctx do
      add(ctx, "a", AskTest.url("a"))
      service = start(ctx, client: AskTest, interval_ms: 60_000)
      :ok = Service.watch("1h", service)
      assert_receive {:token_usage, "1h", %{"a" => %{result: :pending}}}
      # Else these two would take the places of "b".
      answer("a", :now, now_reply())
      answer("a", "1h", usage_reply("1h"))
      add(ctx, "b", AskTest.url("b"))
      assert_receive {:token_usage, "1h", %{"b" => %{name: "Host b", result: :pending}}}, 1_000
      answer("b", "1h", usage_reply("1h"))
      assert_receive {:token_usage, "1h", %{"b" => %{result: {:ok, _}}}}, 1_000
    end

    test "a host with an unreadable token is configured", ctx do
      dir = Path.join(System.tmp_dir!(), "rexweb-usage-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      opts = [name: nil, db_path: Path.join(dir, "rexweb.db"), no_local_host?: true]
      {:ok, registry} = HostRegistry.start_link(opts)
      add(%{registry: registry}, "a", AskTest.url("a"))
      GenServer.stop(registry)
      opts = [{:secret_key_base, String.duplicate("another", 10)} | opts]
      {:ok, registry} = HostRegistry.start_link(opts)

      service = start(%{ctx | registry: registry}, client: AskTest)
      assert %{configured?: true, rates: nil, hosts: [host]} = Service.snapshot(service)
      assert host == %{id: "a", name: "Host a", state: {:error, :token_unreadable}, rates: nil}
      :ok = Service.watch("1h", service)
      assert_receive {:token_usage, "1h", %{"a" => %{result: {:error, :token_unreadable}}}}
      refute_receive {:asked, _, _, _, _}, 100

      add(%{registry: registry}, "a", AskTest.url("a"))
      answer("a", :now, now_reply())
      wait_until(fn -> match?(%{"a" => {:ok, _}}, states(service)) end)
    end
  end

  describe "watching" do
    test "two drawers cause one request, and a closed tab ends its watch", ctx do
      fake = add_fake(ctx, "a")
      service = start(ctx, interval_ms: 300)
      one = drawer(service, "1h")
      two = drawer(service, "1h")

      for drawer <- [one, two] do
        assert_receive {^drawer, {:token_usage, "1h", %{"a" => %{result: {:ok, _}} = host}}},
                       1_000

        assert host.name == "Host a"
      end

      assert count(fake, "/v1/usage") == 1
      close(one)
      wait_until(fn -> count(fake, "/v1/usage") == 2 end)
      close(two)
      wait_until(fn -> :sys.get_state(service).watchers == %{} end)
      asked = count(fake, "/v1/usage")
      Process.sleep(400)
      assert count(fake, "/v1/usage") == asked
      assert count(fake, "/v1/now") > 2
    end

    test "has one range per process, until unwatch", ctx do
      add(ctx, "a", AskTest.url("a"))
      service = start(ctx, client: AskTest)
      :ok = Service.watch("1h", service)
      answer("a", "1h", usage_reply("1h"))
      assert_receive {:token_usage, "1h", %{"a" => %{result: {:ok, _}}}}, 1_000

      :ok = Service.watch("7d", service)
      for _ <- 1..2, do: answer("a", "7d", usage_reply("7d"))
      assert_receive {:token_usage, "7d", %{"a" => %{result: {:ok, _}}}}, 1_000
      :ok = Service.unwatch(service)
      :ok = Service.unwatch(service)
      flush()
      refute_receive {:asked, _, "1h", _, _}, 150
      refute_received {:token_usage, _, _}
      refute_received {:asked, _, "7d", _, _}

      assert_raise FunctionClauseError, fn -> Service.watch("2h", service) end
    end

    defp flush do
      receive do
        _ -> flush()
      after
        0 -> :ok
      end
    end

    test "starts from the cache only while that is new, and drops it later", ctx do
      add(ctx, "a", AskTest.url("a"))

      service =
        start(ctx,
          client: AskTest,
          interval_ms: 60_000,
          max_cache_age_ms: 200,
          drop_cache_ms: 400
        )

      :ok = Service.watch("1h", service)
      answer("a", "1h", usage_reply("1h"))
      assert_receive {:token_usage, "1h", %{"a" => %{result: {:ok, _}}}}, 1_000
      :ok = Service.unwatch(service)
      flush()

      :ok = Service.watch("1h", service)
      assert_received {:token_usage, "1h", %{"a" => %{result: {:ok, _}}}}
      :ok = Service.unwatch(service)
      Process.sleep(250)
      :ok = Service.watch("1h", service)
      assert_received {:token_usage, "1h", %{"a" => %{result: :pending}}}
      answer("a", "1h", usage_reply("1h"))

      wait_until(fn -> cached(service) == ["1h"] end)
      :ok = Service.unwatch(service)
      assert cached(service) == ["1h"]
      wait_until(fn -> cached(service) == [] end)
      assert :sys.get_state(service).ranges == %{}
    end

    defp cached(service) do
      for {_, source} <- :sys.get_state(service).sources,
          {range, %{result: {:ok, _}}} when range != :now <- source.fetches,
          do: range
    end

    test "gives the error of a host that fails after a success, and new numbers later", ctx do
      add(ctx, "a", AskTest.url("a"))
      service = start(ctx, client: AskTest, interval_ms: 100)
      :ok = Service.watch("1h", service)
      answer("a", :now, now_reply())
      answer("a", "1h", usage_reply("1h"))
      assert_receive {:token_usage, "1h", %{"a" => %{result: {:ok, _}}}}, 1_000

      answer("a", "1h", {:error, :unavailable})
      assert_receive {:token_usage, "1h", %{"a" => %{result: {:error, :unavailable}}}}, 1_000

      # Now the whole host fails, so its usage isn't asked for.
      answer("a", :now, {:error, :unreachable})
      assert_receive {:token_usage, "1h", %{"a" => %{result: {:error, :unreachable}}}}, 1_000
      flush_asked("1h")
      :ok = Service.watch("7d", service)
      assert_receive {:token_usage, "7d", %{"a" => %{result: {:error, :unreachable}}}}
      refute_receive {:asked, "a", "7d", _, _}, 50

      answer("a", :now, now_reply())
      answer("a", "7d", usage_reply("7d"))
      assert_receive {:token_usage, "7d", %{"a" => %{result: {:ok, _}}}}, 1_000
    end

    test "never shows the numbers from before an outage again", ctx do
      add(ctx, "a", AskTest.url("a"))
      service = start(ctx, client: AskTest, interval_ms: 300)
      :ok = Service.watch("1h", service)
      answer("a", :now, now_reply())
      answer("a", "1h", usage_reply("1h"))
      # Hangs until the host is known to be down.
      assert_receive {:asked, "a", "1h", pid, _}, 1_000
      answer("a", :now, {:error, :unreachable})
      wait_until(fn -> states(service)["a"] == {:error, :unreachable} end)
      send(pid, {:reply, usage_reply("1h")})
      wait_until(fn -> map_size(:sys.get_state(service).jobs) == 0 end)
      flush()

      answer("a", :now, now_reply())
      assert_receive {:token_usage, "1h", %{"a" => %{result: :pending}}}, 1_000
      answer("a", "1h", usage_reply("1h"))
      assert_receive {:token_usage, "1h", %{"a" => %{result: {:ok, _}}}}, 1_000
    end

    defp flush_asked(kind) do
      receive do
        {:asked, _, ^kind, _, _} -> flush_asked(kind)
      after
        0 -> :ok
      end
    end

    test "brings many answers together in few messages", ctx do
      for i <- 1..20, do: add(ctx, "h#{i}", AskTest.url("h#{i}"))
      service = start(ctx, client: AskTest, interval_ms: 60_000, watcher_ms: 1_000)
      :ok = Service.watch("1h", service)

      # In any order, as only four requests run at once.
      for _ <- 1..40 do
        assert_receive {:asked, _, kind, pid, _}, 1_000
        send(pid, {:reply, if(kind == :now, do: now_reply(), else: usage_reply(kind))})
      end

      all? = fn by_host -> Enum.all?(by_host, &match?({_, %{result: {:ok, _}}}, &1)) end
      assert messages_until(all?, 0) <= 4
    end

    defp messages_until(done?, count) do
      assert_receive {:token_usage, "1h", by_host}, 3_000
      if done?.(by_host), do: count + 1, else: messages_until(done?, count + 1)
    end
  end

  describe "testing settings" do
    test "gives the readers or the reason, also when polling is off", ctx do
      fake = start_supervised!(FakeTokenFlow)
      service = start(ctx, interval_ms: nil)
      settings = FakeTokenFlow.settings(fake)

      assert {:ok, %{"claude" => :ok, "codex" => :ok, "agy" => :not_found}} ==
               Service.test(settings, service)

      wrong = %{settings | token: Secret.wrap(String.duplicate("x", 32))}
      assert {:error, :unauthorized} = Service.test(wrong, service)
      assert {:error, :token_unreadable} = Service.test(%{settings | token: nil}, service)
      assert Service.snapshot(service).hosts == []
    end

    test "waits for its turn, but not forever, and ends with its caller", ctx do
      add(ctx, "a", AskTest.url("a"))
      service = start(ctx, client: AskTest, test_wait_ms: 100)
      assert_receive {:asked, "a", :now, pid, _}, 1_000

      settings = %Settings{
        host_id: "a",
        url: AskTest.url("a"),
        token: Secret.wrap("other"),
        source: :saved
      }

      assert {:error, :timeout} = Service.test(settings, service)
      send(pid, {:reply, {:error, :unreachable}})

      other = %{settings | url: AskTest.url("b")}
      caller = spawn(fn -> Service.test(other, service) end)
      assert_receive {:asked, "b", :now, request, _}, 1_000
      ref = Process.monitor(request)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}, 1_000
    end
  end

  test "polling is off in tests by default", ctx do
    fake = add_fake(ctx, "a")
    config = [name: nil, registry: ctx.registry, topic: ctx.topic]
    service = start_supervised!({Service, config})
    :ok = Service.watch("1h", service)
    assert_receive {:token_usage, "1h", %{"a" => %{result: :pending}}}
    Process.sleep(100)
    assert FakeTokenFlow.requests(fake) == []
    assert %{configured?: true, hosts: [%{state: :pending}]} = Service.snapshot(service)
  end

  test "without the service nothing crashes" do
    down = :no_such_usage_service
    settings = %Settings{host_id: "a", url: "http://a", token: Secret.wrap("t"), source: :saved}
    assert Service.snapshot(down) == %{configured?: false, rates: nil, hosts: []}
    assert Service.watch("1h", down) == :ok
    assert Service.unwatch(down) == :ok
    assert Service.test(settings, down) == {:error, :unavailable}
  end

  test "a caller survives the end of the service during its call", ctx do
    service = start(ctx, client: AskTest)

    settings = %Settings{
      host_id: "a",
      url: AskTest.url("a"),
      token: Secret.wrap("t"),
      source: :saved
    }

    task = Task.async(fn -> Service.test(settings, service) end)
    assert_receive {:asked, "a", :now, _, _}, 1_000

    capture_log(fn ->
      Process.exit(service, :kill)
      assert Task.await(task) == {:error, :unavailable}
    end)
  end

  test "the state shows no token", ctx do
    fake = add_fake(ctx, "a")
    service = start(ctx)
    wait_until(fn -> match?(%{"a" => {:ok, _}}, states(service)) end)
    state = :sys.get_state(service)

    for text <- [
          inspect(state, limit: :infinity, printable_limit: :infinity, structs: false),
          to_string(:io_lib.format("~p", [state]))
        ],
        do: refute(text =~ FakeTokenFlow.token(fake))
  end
end

defmodule RexWeb.TokenUsageServiceCrashTest do
  # Not async, because it kills the service of the application.
  use ExUnit.Case, async: false

  alias RexWeb.TokenUsage.Service

  setup do
    on_exit(fn ->
      # It is off after too many crashes.
      Supervisor.restart_child(RexWeb.Supervisor, RexWeb.TokenUsage)
      wait_for_service(nil)
    end)
  end

  defp wait_for_service(old, tries \\ 200) do
    case Process.whereis(Service) do
      pid when is_pid(pid) and pid != old -> pid
      _ when tries == 0 -> flunk("the service didn't start again")
      _ -> Process.sleep(10) && wait_for_service(old, tries - 1)
    end
  end

  defp others do
    for {id, pid, _, _} <- Supervisor.which_children(RexWeb.Supervisor),
        id != RexWeb.TokenUsage,
        do: {id, pid}
  end

  test "a crash restarts only the service, and drawers are told" do
    before = others()

    assert {RexWeb.TerminalSupervisor, terminals} =
             List.keyfind(before, RexWeb.TerminalSupervisor, 0)

    assert {RexWebWeb.Endpoint, _} = List.keyfind(before, RexWebWeb.Endpoint, 0)
    {:ok, terminal} = DynamicSupervisor.start_child(terminals, {Agent, fn -> :open end})
    :ok = Phoenix.PubSub.subscribe(RexWeb.PubSub, Service.topic())

    service = wait_for_service(nil)
    Process.exit(service, :kill)
    assert_receive :token_usage_started, 1_000
    assert wait_for_service(service) != service
    assert %{hosts: _} = Service.snapshot()
    assert others() == before
    assert Agent.get(terminal, & &1) == :open
    DynamicSupervisor.terminate_child(terminals, terminal)
  end

  test "crashes without end switch off only the usage" do
    before = others()

    kill_until_off()
    assert others() == before
    assert Service.snapshot() == %{configured?: false, rates: nil, hosts: []}
    assert Service.watch("1h") == :ok
  end

  defp kill_until_off(tries \\ 500) do
    case List.keyfind(Supervisor.which_children(RexWeb.Supervisor), RexWeb.TokenUsage, 0) do
      {_, :undefined, _, _} ->
        :ok

      _ when tries == 0 ->
        flunk("the supervisor of the service still runs")

      _ ->
        if pid = Process.whereis(Service), do: Process.exit(pid, :kill)
        Process.sleep(10)
        kill_until_off(tries - 1)
    end
  end
end
