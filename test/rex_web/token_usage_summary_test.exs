defmodule RexWeb.TokenUsageSummaryTest do
  use ExUnit.Case, async: true

  alias RexWeb.TokenUsage.{Counts, Summary, Usage}

  defp counts(n), do: %Counts{input: n, cache_write: 10 * n, cache_read: 1_000 * n, output: n}
  defp shown(n), do: %{new_input: 11 * n, output: n, cache_read: 1_000 * n, usage: 12 * n}

  # Bars of ten seconds, one for each of `starts`, with the same harnesses.
  defp usage(starts, harnesses, changes \\ []) do
    bars = for start <- starts, do: %{start: start, harnesses: per_harness(harnesses, 1)}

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

  test "bars are united by their start, with one more than the range has at most" do
    starts = &Enum.to_list(&1..(&1 + 290)//10)
    one = &{:ok, usage(starts.(&1), %{"claude" => 1})}
    by_host = %{"a" => host("A", one.(10)), "b" => host("B", one.(0))}
    bars = Summary.combine(by_host, :all).bars
    assert Enum.map(bars, & &1.start) == Enum.to_list(0..300//10)
    assert Enum.map(bars, & &1.all.usage) == [12] ++ List.duplicate(24, 29) ++ [12]

    by_host = Map.put(by_host, "c", host("C", one.(100_000)))
    bars = Summary.combine(by_host, :all).bars
    assert length(bars) == 31
    assert bars == Enum.sort_by(bars, & &1.start)
    assert List.last(bars).start == 100_290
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

    assert %{totals: nil, rates: nil, bars: [], notes: []} = Summary.combine(%{}, :all)
    assert %{totals: nil, rates: nil, bars: [], notes: []} = Summary.combine(%{}, "gone")

    # An idle host does have a rate, and it is zero.
    idle = %{"a" => host("A", {:ok, usage([0], %{})}, rates: %{})}
    assert %{totals: %{all: %{usage: 0}}, rates: %{all: rate}} = Summary.combine(idle, :all)
    assert rate == %{input: 0.0, output: 0.0}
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
             %{kind: :no_answer, host: "B", reason: :unauthorized},
             %{kind: :no_answer, host: "C", reason: :pending}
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
             %{kind: :no_answer, host: "A", reason: :unauthorized},
             %{kind: :importing, host: "B"}
           ]
  end
end
