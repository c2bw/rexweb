defmodule RexWeb.TokenUsageChartTest do
  use ExUnit.Case, async: true

  alias RexWeb.TokenUsage.Chart

  defp counts(usage), do: %{new_input: usage, output: 0, cache_read: 7, usage: usage}

  # One bar of a minute for each list of `{harness, usage}`.
  defp bars(list) do
    for {harnesses, index} <- Enum.with_index(list) do
      %{
        start: index * 60,
        all: harnesses |> Enum.map(&elem(&1, 1)) |> Enum.sum() |> counts(),
        harnesses: for({harness, usage} <- harnesses, do: {harness, counts(usage)})
      }
    end
  end

  defp build(list), do: list |> bars() |> Chart.build(60)
  defp values(chart), do: Enum.map(chart.grid, & &1.value)
  defp drawn(bar), do: Enum.sum_by(bar.segments, & &1.height) + 2 * (length(bar.segments) - 1)

  test "the grid has a few round values, and room for the highest bar" do
    for {highest, grid} <- [
          {1, [0, 1]},
          {3, [0, 1, 2, 3]},
          {4, [0, 1, 2, 3, 4]},
          {5, [0, 2, 4, 6]},
          {100, [0, 50, 100]},
          {101, [0, 50, 100, 150]},
          {1_234_567, [0, 500_000, 1_000_000, 1_500_000]},
          {8_000, [0, 2_000, 4_000, 6_000, 8_000]}
        ] do
      assert values(build([[{"claude", highest}]])) == grid
    end

    for exponent <- 0..18, digit <- 1..9, more <- [0, 1] do
      highest = digit * 10 ** exponent + more
      chart = build([[{"claude", highest}]])
      assert length(chart.grid) in 2..5
      assert List.last(values(chart)) >= highest
      [_, step | _] = values(chart)
      assert (step |> Integer.to_string() |> String.trim_trailing("0")) in ~w(1 2 5)
      assert %{value: 0, y: y} = hd(chart.grid)
      assert y == chart.height
      assert List.last(chart.grid).y == 0
    end
  end

  test "segments are stacked from the bottom, with gaps, up to the usage" do
    chart = build([[{"claude", 500}, {"codex", 300}, {"agy", 0}, {"pi", 200}], [{"claude", 250}]])
    assert [first, second] = chart.bars
    assert Enum.map(first.segments, & &1.series) == ~w(claude codex pi)
    assert Enum.map(first.segments, & &1.top?) == [false, false, true]
    assert_in_delta drawn(first), chart.height, 0.05
    assert_in_delta drawn(second), chart.height / 4, 0.05

    [claude, codex, pi] = first.segments
    assert_in_delta claude.y + claude.height, chart.height, 0.05
    assert_in_delta codex.y + codex.height, claude.y - 2, 0.05
    assert_in_delta pi.y + pi.height, codex.y - 2, 0.05
    assert_in_delta pi.y, 0, 0.05
    assert_in_delta claude.height / codex.height, 5 / 3, 0.01
  end

  test "tiny values stay visible without making the bar higher, and zero draws nothing" do
    chart = build([[{"claude", 999_998}, {"codex", 1}, {"pi", 1}], [{"codex", 1}], []])
    assert [high, tiny, empty] = chart.bars
    assert [%{height: most}, %{height: 1.0}, %{height: 1.0}] = high.segments
    assert most > 150
    assert_in_delta drawn(high), chart.height, 0.05
    assert [%{height: 1.0, top?: true}] = tiny.segments
    assert empty.segments == []

    # Too low for its parts, but none of them is lost or below the plot.
    chart = build([[{"claude", 1_000_000}], [{"claude", 1}, {"codex", 1}, {"agy", 1}]])
    assert Enum.map(List.last(chart.bars).segments, & &1.height) == [1.0, 1.0, 1.0]
    assert hd(List.last(chart.bars).segments).y == chart.height - 1
  end

  test "bars share the width, and the newest one is still filling" do
    chart = build(List.duplicate([{"claude", 1}], 30))
    assert Enum.map(chart.bars, & &1.start) == Enum.to_list(0..1_740//60)
    assert Enum.map(chart.bars, & &1.stop) == Enum.to_list(60..1_800//60)
    assert hd(chart.bars).x == 0
    assert_in_delta Enum.sum_by(chart.bars, & &1.width), 100, 0.01
    last = List.last(chart.bars)
    assert_in_delta last.x + last.width, 100, 0.01
    assert Enum.map(chart.bars, & &1.so_far?) == List.duplicate(false, 29) ++ [true]
  end

  test "a bar that is missing leaves its place empty" do
    [first, _, third] = bars([[{"claude", 1}], [], [{"claude", 1}]])
    chart = Chart.build([first, third], 60)
    assert [_, %{start: 60, segments: [], all: %{usage: 0}, rows: []}, _] = chart.bars
  end

  test "one unknown harness has its own name, and several are drawn as Other" do
    chart = build([[{"claude", 1}, {"zed", 1}]])
    assert chart.legend == [{"claude", "Claude"}, {"zed", "zed"}]
    assert Enum.map(hd(chart.bars).segments, & &1.series) == ~w(claude zed)

    chart =
      build([[{"claude", 2}, {"abc", 1}, {"zed", 1}], [{"claude", 1}, {"abc", 0}, {"zed", 3}]])

    assert chart.legend == [{"claude", "Claude"}, {"other", "Other (abc, zed)"}]
    assert [[claude, other], [_, _]] = Enum.map(chart.bars, & &1.segments)
    assert other.series == "other"
    assert_in_delta claude.height, other.height, 0.01
    # The tooltip names each of them.
    assert Enum.map(hd(chart.bars).rows, &elem(&1, 0)) == ~w(claude abc zed)
    assert Enum.map(List.last(chart.bars).rows, &elem(&1, 0)) == ~w(claude zed)
  end

  # One bar of a minute for each list of `{model, usage}`. A model is of Claude, unless it
  # says otherwise.
  defp build_models(list, slots \\ %{}) do
    bars =
      for {models, index} <- Enum.with_index(list) do
        models =
          Map.new(models, fn
            {{harness, name}, usage} -> {{harness, name}, counts(usage)}
            {name, usage} -> {{"claude", name}, counts(usage)}
          end)

        %{start: index * 60, models: models}
      end

    Chart.build_models(bars, 60, slots)
  end

  test "models are stacked by their use in the whole timeframe" do
    {chart, slots} = build_models([[{"a", 1}, {"b", 9}], [{"a", 5}], [], [{"b", 0}]])
    assert slots == %{1 => {"claude", "b"}, 2 => {"claude", "a"}}
    assert chart.legend == [{"model-1", "b"}, {"model-2", "a"}]
    assert chart.totals == %{"model-1" => 9, "model-2" => 6}

    assert chart.models == [
             %{
               model: {"claude", "b"},
               series: "model-1",
               label: "b",
               counts: %{new_input: 9, output: 0, cache_read: 14, usage: 9}
             },
             %{
               model: {"claude", "a"},
               series: "model-2",
               label: "a",
               counts: %{new_input: 6, output: 0, cache_read: 14, usage: 6}
             }
           ]

    assert [first, second, empty, zero] = chart.bars
    assert Enum.map(first.segments, & &1.series) == ~w(model-1 model-2)
    assert Enum.map(first.segments, & &1.top?) == [false, true]
    assert Enum.map(first.rows, &elem(&1, 1)) == ["b", "a"]
    assert %{usage: 10, cache_read: 14} = first.all
    assert_in_delta drawn(first), chart.height, 0.05
    assert Enum.map(second.segments, & &1.series) == ["model-2"]
    assert {empty.segments, empty.rows, zero.segments, zero.rows} == {[], [], [], []}
  end

  test "models beyond the first five are drawn together" do
    seven = for {name, usage} <- Enum.zip(~w(a b c d e f g), 7..1//-1), do: {name, usage * 10}
    {chart, _} = build_models([seven, [{"f", 5}]])
    assert Enum.map(chart.legend, &elem(&1, 1)) == ~w(a b c d e) ++ ["Other (2 models)"]
    assert chart.totals["other"] == 35

    assert Enum.map(chart.models, &{&1.series, &1.label, &1.counts.usage}) == [
             {"model-1", "a", 70},
             {"model-2", "b", 60},
             {"model-3", "c", 50},
             {"model-4", "d", 40},
             {"model-5", "e", 30},
             {"other", "f", 25},
             {"other", "g", 10}
           ]

    [first, second] = chart.bars
    assert List.last(first.segments).series == "other"
    assert {"other", "Other (2 models)", %{usage: 30, cache_read: 14}} = List.last(first.rows)
    assert [%{series: "other"}] = second.segments

    # One is drawn under its own name.
    {chart, _} = build_models([Enum.take(seven, 6)])
    assert List.last(chart.legend) == {"other", "f"}
  end

  test "a model keeps its colour, and a new one takes a free one" do
    {_, slots} = build_models([[{"a", 5}, {"b", 4}, {"c", 3}]])
    {chart, slots} = build_models([[{"c", 9}, {"d", 5}, {"a", 1}]], slots)
    assert chart.legend == [{"model-3", "c"}, {"model-4", "d"}, {"model-1", "a"}]

    # B is remembered as long as there is a colour left.
    {_, slots} = build_models([[{"e", 1}]], slots)
    {chart, slots} = build_models([[{"b", 1}]], slots)
    assert chart.legend == [{"model-2", "b"}]

    six = for name <- ~w(f a b c d), do: {name, 1}
    {chart, slots} = build_models([six], slots)
    assert {"model-5", "f"} in chart.legend
    assert {"model-2", "b"} in chart.legend
    assert map_size(slots) == 5

    assert build_models([], slots) == {nil, slots}
    assert build_models([[], [{"a", 0}]], slots) == {nil, slots}
  end

  test "a model has the name of its harness where its own doesn't tell" do
    models = [{{"agy", "unknown"}, 4}, {"opus", 3}, {{"codex", "opus"}, 2}, {"haiku", 1}]
    {chart, _} = build_models([models])

    assert Enum.map(chart.legend, &elem(&1, 1)) ==
             ["Unknown (AGY)", "opus (Claude)", "opus (Codex)", "haiku"]
  end

  test "the legend leaves out what has no usage, and without any there is no chart" do
    chart = build([[{"claude", 0}, {"codex", 3}]])
    assert chart.legend == [{"codex", "Codex"}]
    assert chart.models == nil
    assert build([[{"claude", 0}], []]) == nil
    assert Chart.build([], nil) == nil
  end
end
