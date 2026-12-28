defmodule RexWeb.TokenUsageSchedulerTest do
  use ExUnit.Case, async: true

  alias RexWeb.TokenUsage.{Scheduler, Secret, Settings}

  @now 1_000_000

  # A source that answers quickly, with its rates due `due_in` milliseconds from now.
  defp source(name, due_in, changes \\ []) do
    changes = Map.new(changes)
    result = Map.get(changes, :result, {:ok, :now})
    usage = Map.get(changes, :usage, %{})

    %{
      settings: settings(name),
      quick?: Map.get(changes, :quick?, true),
      fetches: Map.put(usage, :now, fetch(due_in, result))
    }
  end

  defp fetch(due_in, result \\ {:ok, :answer}) do
    failures = if match?({:error, _}, result), do: 1, else: 0
    %{result: result, at: nil, due_at: @now + due_in, failures: failures}
  end

  defp settings(name) do
    %Settings{host_id: name, url: "http://#{name}", token: Secret.wrap("t"), source: :saved}
  end

  defp running(name, changes \\ []),
    do: Map.merge(%{url: "http://#{name}", slow?: false, started_at: @now}, Map.new(changes))

  defp next(sources, changes \\ []) do
    work = %{
      sources: Map.new(sources, &{&1.settings.url, &1}),
      watched: ["1h"],
      tests: [],
      running: [],
      slow_ms: 1_000,
      head_start_ms: 60_000
    }

    with %{} = request <- Scheduler.next(Map.merge(work, Map.new(changes)), @now),
         do: {request.settings.host_id, request.kind}
  end

  test "what is due longest comes first, and nothing before its time" do
    assert next([]) == nil
    assert next([source("a", 1)]) == nil
    assert next([source("a", 0), source("b", -5), source("c", 5)]) == {"b", :now}
  end

  test "at most four run at once, and at most three slow ones" do
    quick = for i <- 1..4, do: running("r#{i}")
    [_ | slow] = for i <- 1..4, do: running("s#{i}", slow?: true)
    a = source("a", 0)
    assert next([a], running: Enum.take(quick, 3)) == {"a", :now}
    assert next([a], running: quick) == nil
    assert next([a], running: slow) == {"a", :now}

    # What failed or was slow last time, and what is new, can't have the last place.
    for quick? <- [false, nil] do
      b = source("b", -100, quick?: quick?)
      assert next([b], running: tl(slow)) == {"b", :now}
      assert next([b], running: slow) == nil
      assert next([a, b], running: slow) == {"a", :now}
    end

    # A request that runs for long is slow too.
    late = running("late", started_at: @now - 1_000)
    assert next([source("b", 0, quick?: false)], running: [late | tl(slow)]) == nil
  end

  test "hosts that answer come before new ones, and those before failing ones" do
    live = source("live", 0, quick?: false)
    new = source("new", -100, quick?: nil, result: :pending)
    dead = source("dead", -200, quick?: false, result: {:error, :timeout})
    assert next([dead, new, live]) == {"live", :now}
    assert next([dead, new]) == {"new", :now}
    assert next([dead]) == {"dead", :now}

    # But nobody waits forever.
    dead = source("dead", -120_001, quick?: false, result: {:error, :timeout})
    assert next([dead, new, live]) == {"dead", :now}
  end

  test "a host is asked for one thing at a time, and first for its rates" do
    usage = %{"1h" => fetch(-500), "7d" => fetch(-600)}
    assert next([source("a", 5_000, usage: usage)]) == {"a", "1h"}
    assert next([source("a", 5_000, usage: usage)], running: [running("a")]) == nil
    assert next([source("a", 0, usage: usage)]) == {"a", :now}

    # Its rates are being asked for, so they are overdue until the answer.
    assert next([source("a", 0, usage: usage)], running: [running("a")]) == nil
    assert next([source("a", 5_000, usage: usage)], watched: []) == nil
  end

  test "usage waits until the host has answered" do
    usage = %{"1h" => fetch(-500)}

    for result <- [:pending, {:error, :timeout}],
        due_in <- [0, 5_000],
        source = source("a", due_in, usage: usage, result: result, quick?: false) do
      assert next([source]) == if(due_in == 0, do: {"a", :now})
    end

    # Slow is not dead.
    assert next([source("a", 5_000, usage: usage, quick?: false)]) == {"a", "1h"}
  end

  test "tests of settings come first, but count as slow" do
    tests = [%{settings: settings("y"), since: 5}, %{settings: settings("x"), since: 4}]
    a = source("a", -500)
    assert next([a], tests: tests) == {"x", :now}
    assert next([a], tests: tests, running: [running("x")]) == {"y", :now}
    slow = for i <- 1..3, do: running("s#{i}", slow?: true)
    assert next([a], tests: tests, running: slow) == {"a", :now}
  end

  test "wanted lists what is asked for, due or not" do
    usage = %{"1h" => fetch(5_000), "7d" => fetch(0)}

    kinds = fn source ->
      for {"a", _, kind, _} <- Scheduler.wanted(%{"a" => source}, ["1h"]), do: kind
    end

    assert Enum.sort(kinds.(source("a", 5_000, usage: usage))) == [:now, "1h"]
    assert kinds.(source("a", 5_000, usage: usage, result: {:error, :timeout})) == [:now]
  end
end
