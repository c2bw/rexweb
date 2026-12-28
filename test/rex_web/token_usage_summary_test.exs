defmodule RexWeb.TokenUsageSummaryTest do
  use ExUnit.Case, async: true

  alias RexWeb.TokenUsage.{Counts, Summary, Usage}

  defp counts(n), do: %Counts{input: n, cache_write: 10 * n, cache_read: 1_000 * n, output: n}
  defp shown(n), do: %{new_input: 11 * n, output: n, cache_read: 1_000 * n, usage: 12 * n}

  # Bars of ten seconds, one for each of `starts`, with the same harnesses.
  defp usage(starts, harnesses, changes \\ []) do
    bars =
      for start <- starts, do: %{start: start, harnesses: per_harness(harnesses, 1), models: nil}

    struct!(
      %Usage{
        range: "5m",
        from: hd(starts),
        to: List.last(starts) + 10,
        bar_seconds: 10,
        totals: per_harness(harnesses, length(starts)),
        bars: bars,
        readers: Map.new(harnesses, fn {harness, _} -> {harness, :ok} end),
        store: :ok,
        importing?: false
      },
      changes
    )
  end

  defp per_harness(harnesses, times),
    do: Map.new(harnesses, fn {h, n} -> {h, counts(n * times)} end)

  defp host(name, result, extra \\ []),
    do: Map.merge(%{name: name, result: result, rates: nil, same_as: nil}, Map.new(extra))

  test "sums totals, bars and rates over hosts, or shows one" do
    by_host = %{
      "a" =>
        host("A", {:ok, usage([0, 10], %{"claude" => 1, "codex" => 2})},
          rates: %{"claude" => %{input: 1.5, output: 0.5}}
        ),
      "b" =>
        host("B", {:ok, usage([0, 10], %{"claude" => 3})},
          rates: %{"claude" => %{input: 2.0, output: 1.0}, "codex" => %{input: 1.0, output: 0.0}}
        )
    }

    assert Summary.combine(by_host, :all) == %{
             totals: %{all: shown(12), harnesses: [{"claude", shown(8)}, {"codex", shown(4)}]},
             bars:
               for start <- [0, 10] do
                 %{
                   start: start,
                   all: shown(6),
                   harnesses: [{"claude", shown(4)}, {"codex", shown(2)}]
                 }
               end,
             model_bars: [%{start: 0, models: %{}}, %{start: 10, models: %{}}],
             without_models: ["A", "B"],
             bar_seconds: 10,
             rates: %{
               all: %{input: 4.5, output: 1.5},
               harnesses: [
                 {"claude", %{input: 3.5, output: 1.5}},
                 {"codex", %{input: 1.0, output: 0.0}}
               ]
             },
             notes: [],
             complete?: true
           }

    assert %{totals: %{all: all}, rates: %{all: %{input: 1.5, output: 0.5}}, complete?: true} =
             Summary.combine(by_host, "a")

    assert all == shown(6)
    assert Summary.rate(by_host) == %{input: 4.5, output: 1.5}
  end

  test "harnesses are always in the same order, also unknown ones" do
    names = ~w(zed pi agy abc codex claude)
    by_host = %{"a" => host("A", {:ok, usage([0], Map.new(names, &{&1, 1}))})}
    order = ~w(claude codex agy pi abc zed)
    summary = Summary.combine(by_host, :all)
    assert Enum.map(summary.totals.harnesses, &elem(&1, 0)) == order
    assert Enum.map(hd(summary.bars).harnesses, &elem(&1, 0)) == order

    # A harness that is only known from a rate or a reader is in all parts too.
    usage = usage([0], %{}, readers: %{"codex" => :ok, "agy" => :not_found})
    rates = %{"claude" => %{input: 1.0, output: 1.0}}
    summary = Summary.combine(%{"a" => host("A", {:ok, usage}, rates: rates)}, :all)

    for part <- [summary.totals, summary.rates, hd(summary.bars)],
        do: assert(Enum.map(part.harnesses, &elem(&1, 0)) == ~w(claude codex))
  end

  # Thirty bars of this many seconds, the newest of which starts at `newest`.
  defp until(newest, bar) do
    usage = usage(Enum.to_list((newest - 29 * bar)..newest//bar), %{"claude" => 1})
    {:ok, %{usage | bar_seconds: bar, to: newest + bar}}
  end

  defp hosts(newest, bar \\ 10) do
    for {newest, i} <- Enum.with_index(newest, 1),
        into: %{},
        do: {"h#{i}", host("H#{i}", until(newest, bar))}
  end

  defp starts(summary), do: Enum.map(summary.bars, & &1.start)
  defp clocks(summary), do: for(%{kind: :clock_differs, host: host} <- summary.notes, do: host)

  test "bars are united by their start, with one more than the range has at most" do
    bars = Summary.combine(hosts([300, 290]), :all).bars
    assert Enum.map(bars, & &1.start) == Enum.to_list(0..300//10)
    assert Enum.map(bars, & &1.all.usage) == [12] ++ List.duplicate(24, 29) ++ [12]

    for newest <- [[290, 300, 300], [300, 290, 290]],
        do: assert(starts(Summary.combine(hosts(newest), :all)) == Enum.to_list(0..300//10))
  end

  test "a host with another clock doesn't push out the bars of the others" do
    others = Enum.to_list(100_000..100_290//10)

    for wrong <- [0, 99_000, 101_000, 10_000_000], place <- 0..2 do
      newest = List.insert_at([100_290, 100_290], place, wrong)
      summary = Summary.combine(hosts(newest), :all)
      assert {wrong, others -- starts(summary)} == {wrong, []}
      assert length(summary.bars) <= 31
      assert clocks(summary) == ["H#{place + 1}"]
      # Its tokens are counted all the same.
      assert summary.totals.all.usage == 3 * 30 * 12
      assert summary.complete?
    end

    # Far apart but close enough for no note, which is where short bars are.
    summary = Summary.combine(hosts([100_290, 100_290, 100_390]), :all)
    assert others -- starts(summary) == []
    assert clocks(summary) == []
  end

  test "a clock is worth a note from more than one bar and two minutes" do
    for {bar, apart, noted?} <- [
          {10, 110, false},
          {10, 120, true},
          {60, 120, true},
          {120, 120, false},
          {120, 240, true},
          {3_600, 3_600, false},
          {3_600, 7_200, true}
        ] do
      start = 100 * 3_600
      summary = Summary.combine(hosts([start, start, start + apart], bar), :all)
      assert {bar, apart, clocks(summary)} == {bar, apart, if(noted?, do: ["H3"], else: [])}
    end

    # With two hosts, or as many on each side, nobody knows who is wrong.
    two = hosts([10_000, 20_000])
    assert clocks(Summary.combine(two, :all)) == ["H1", "H2"]
    assert length(Summary.combine(two, :all).bars) <= 31
    assert clocks(Summary.combine(hosts([0, 0, 9_000, 9_000]), :all)) == ~w(H1 H2 H3 H4)

    # Alone there is nothing to compare with.
    assert clocks(Summary.combine(two, "h1")) == []
    assert clocks(Summary.combine(hosts([10_000]), :all)) == []
  end

  test "a host with other bars than most doesn't change the chart" do
    others = hosts([100_290, 100_290])
    single = usage([0], %{"claude" => 1}, bar_seconds: 1_000_000, to: 1_000_000)
    odd = usage([100_203, 100_213], %{"claude" => 1})
    empty = usage([0], %{}, bars: [])

    for {usage, id} <- [{single, "a"}, {single, "z"}, {odd, "a"}, {empty, "a"}] do
      by_host = Map.put(others, id, host("Odd", {:ok, usage}))
      summary = Summary.combine(by_host, :all)
      assert starts(summary) == Enum.to_list(100_000..100_290//10)
      assert summary.bar_seconds == 10
    end
  end

  test "sums models over hosts, and names the hosts that don't report them" do
    with_models = fn starts, models ->
      bars =
        for start <- starts,
            do: %{start: start, harnesses: %{"claude" => counts(9)}, models: models}

      {:ok, usage(starts, %{"claude" => 9}, bars: bars)}
    end

    by_host = %{
      "a" =>
        host(
          "A",
          with_models.([0, 10], %{
            "claude" => [{"opus", counts(1)}, {"haiku", counts(2)}],
            "codex" => [{"opus", counts(5)}]
          })
        ),
      # The same name twice counts twice.
      "b" =>
        host(
          "B",
          with_models.([0, 10], %{"claude" => [{"opus", counts(3)}, {"opus", counts(1)}]})
        ),
      "c" => host("C", with_models.([0, 10], nil)),
      # The same token_flow as C.
      "d" => host("D", with_models.([0, 10], nil), same_as: "c")
    }

    models = %{
      {"claude", "opus"} => shown(5),
      {"claude", "haiku"} => shown(2),
      {"codex", "opus"} => shown(5)
    }

    summary = Summary.combine(by_host, :all)
    assert summary.model_bars == [%{start: 0, models: models}, %{start: 10, models: models}]
    assert summary.without_models == ["C"]
    # The others still count in the first chart.
    assert %{all: %{usage: 324}} = hd(summary.bars)
    assert Summary.combine(by_host, "a").without_models == []
  end

  test "without an answer there are no numbers, not zero" do
    for by_host <- [
          %{"a" => host("A", {:error, :timeout}), "b" => host("B", :pending)},
          %{"a" => host("A", {:error, :token_unreadable})}
        ] do
      summary = Summary.combine(by_host, :all)
      assert %{totals: nil, rates: nil, bars: [], bar_seconds: nil, complete?: false} = summary
      assert Summary.rate(by_host) == nil
    end

    nothing = Summary.combine(%{}, :all)
    assert %{totals: nil, rates: nil, bars: [], notes: [], complete?: true} = nothing

    # An idle host does have a rate, and it is zero.
    idle = %{"a" => host("A", {:ok, usage([0], %{})}, rates: %{})}
    assert %{totals: %{all: %{usage: 0}}, rates: %{all: rate}} = Summary.combine(idle, :all)
    assert rate == %{input: 0.0, output: 0.0}
  end

  test "a host that is gone has no numbers, and they are not complete" do
    by_host = %{"a" => host("A", {:ok, usage([0], %{"claude" => 1})})}

    for by_host <- [by_host, %{}] do
      summary = Summary.combine(by_host, "gone")
      assert %{totals: nil, rates: nil, bars: [], notes: [], complete?: false} = summary
    end
  end

  test "notes say what is missing, as data" do
    readers = %{"claude" => {:failing, "unexpected_format"}, "agy" => :not_found, "pi" => :ok}
    changes = [readers: readers, store: {:failing, "enospc"}, importing?: true]

    by_host = %{
      "a" => host("A", {:ok, usage([0], %{"claude" => 1}, changes)}),
      "b" => host("B", {:error, :unauthorized}, rates: %{"pi" => %{input: 1.0, output: 1.0}}),
      "c" => host("C", :pending)
    }

    summary = Summary.combine(by_host, :all)

    assert summary.notes == [
             %{kind: :reader_failing, host: "A", harness: "claude", reason: "unexpected_format"},
             %{kind: :store_failing, host: "A", reason: "enospc"},
             %{kind: :importing, host: "A"},
             %{kind: :no_answer, host: "B", reason: :unauthorized, counted?: false},
             %{kind: :no_answer, host: "C", reason: :pending, counted?: false}
           ]

    refute summary.complete?
    # Its last rate is still new enough.
    assert summary.rates.all == %{input: 1.0, output: 1.0}

    assert %{complete?: true} = Summary.combine(by_host, "a")
    assert %{notes: [%{host: "B"}], complete?: false} = Summary.combine(by_host, "b")
  end

  test "hosts with one URL are counted once" do
    ok = {:ok, usage([0], %{"claude" => 1}, importing?: true)}
    rates = [rates: %{"claude" => %{input: 1.0, output: 1.0}}]
    twin = [{:same_as, "a"} | rates]
    by_host = %{"a" => host("A", ok, rates), "b" => host("B", ok, twin)}
    summary = Summary.combine(by_host, :all)
    assert summary.totals.all == shown(1)
    assert summary.rates.all == %{input: 1.0, output: 1.0}
    assert summary.notes == [%{kind: :importing, host: "A"}]
    assert Summary.combine(by_host, "b").totals.all == shown(1)

    # The first one has a wrong token. Nothing is missing, but the reason is shown.
    by_host = put_in(by_host["a"], host("A", {:error, :unauthorized}))
    summary = Summary.combine(by_host, :all)
    assert summary.totals.all == shown(1)
    assert summary.rates.all == %{input: 1.0, output: 1.0}
    assert summary.complete?

    assert summary.notes == [
             %{kind: :no_answer, host: "A", reason: :unauthorized, counted?: true},
             %{kind: :importing, host: "B"}
           ]

    # Another URL changes nothing for A, but on its own A has no numbers.
    summary = by_host |> Map.put("c", host("C", {:error, :timeout})) |> Summary.combine(:all)
    refute summary.complete?
    assert [%{host: "A", counted?: true}, _, %{host: "C", counted?: false}] = summary.notes
    assert [%{host: "A", counted?: false}] = Summary.combine(by_host, "a").notes
  end
end
