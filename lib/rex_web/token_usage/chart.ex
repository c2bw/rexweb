defmodule RexWeb.TokenUsage.Chart do
  @moduledoc """
  The geometry of the usage chart, without any side effect.

  Heights and `y` are in pixels from the top of the plot, `x` and `width` in percent of its
  width, so that the chart fits any drawer while gaps and text keep their size. The parts of
  a bar and the gaps between them are together as high as its usage.
  """

  alias RexWeb.TokenUsage.Summary

  @height 160
  @gap 2
  @min_segment 1
  # So there are two to five grid lines, with the one at zero.
  @max_steps 4

  @typedoc "A harness, or `\"other\"` for several that RexWeb doesn't know."
  @type series :: String.t()

  @type segment :: %{harness: series(), y: float(), height: float(), top?: boolean()}

  @typedoc "`harnesses` are all that have usage in this bar, by their own names."
  @type bar :: %{
          start: integer(),
          stop: integer(),
          x: float(),
          width: float(),
          segments: [segment()],
          all: Summary.counts(),
          harnesses: [{String.t(), Summary.counts()}],
          so_far?: boolean()
        }

  @type t :: %{
          height: pos_integer(),
          bar_seconds: pos_integer(),
          grid: [%{value: non_neg_integer(), y: float()}],
          legend: [{series(), label :: String.t()}],
          bars: [bar()]
        }

  @doc "The chart for the bars of `Summary.combine/2`, or `nil` if there is nothing to draw."
  @spec build([map()], pos_integer() | nil) :: t() | nil
  def build(bars, bar_seconds) do
    case bars |> Enum.map(& &1.all.usage) |> Enum.max(fn -> 0 end) do
      0 -> nil
      highest -> build(bars, bar_seconds, highest)
    end
  end

  defp build(bars, bar_seconds, highest) do
    step = step(highest)
    steps = ceil_div(highest, step)
    names = used_harnesses(bars)
    unknown = Enum.reject(names, &Summary.known_harness?/1)
    # One is drawn under its own name.
    folded = if length(unknown) > 1, do: unknown, else: []

    %{
      height: @height,
      bar_seconds: bar_seconds,
      grid:
        for(n <- 0..steps, do: %{value: n * step, y: round_px(@height - @height * n / steps)}),
      legend: legend(names, folded),
      bars: place(bars, bar_seconds, folded, step * steps)
    }
  end

  # The smallest of 1, 2 and 5 x 10^n that gives few lines. In integers, as usage can be
  # larger than what a float holds exactly.
  defp step(highest) do
    1
    |> Stream.iterate(&(&1 * 10))
    |> Stream.flat_map(&[&1, 2 * &1, 5 * &1])
    |> Enum.find(&(ceil_div(highest, &1) <= @max_steps))
  end

  defp ceil_div(a, b), do: div(a + b - 1, b)

  defp used_harnesses(bars) do
    for(bar <- bars, {harness, %{usage: usage}} when usage > 0 <- bar.harnesses, do: harness)
    |> Enum.uniq()
    |> Summary.order_harnesses()
  end

  defp legend(names, folded) do
    own = for name <- names -- folded, do: {name, Summary.harness_name(name)}
    if folded == [], do: own, else: own ++ [{"other", "Other (#{Enum.join(folded, ", ")})"}]
  end

  defp place(bars, bar_seconds, folded, top) do
    by_start = Map.new(bars, &{&1.start, &1})
    first = hd(bars).start
    last = List.last(bars).start
    count = div(last - first, bar_seconds) + 1

    for index <- 0..(count - 1) do
      start = first + index * bar_seconds
      bar = by_start[start] || %{all: Summary.no_counts(), harnesses: []}

      %{
        start: start,
        stop: start + bar_seconds,
        x: Float.round(100 * index / count, 4),
        width: Float.round(100 / count, 4),
        segments: bar.harnesses |> series(folded) |> segments(top),
        all: bar.all,
        harnesses: Enum.filter(bar.harnesses, fn {_, counts} -> counts.usage > 0 end),
        so_far?: start == last
      }
    end
  end

  defp series(harnesses, folded) do
    {other, own} = Enum.split_with(harnesses, fn {name, _} -> name in folded end)
    own = for {name, %{usage: usage}} <- own, do: {name, usage}
    other = Enum.sum_by(other, fn {_, counts} -> counts.usage end)
    Enum.reject(own ++ [{"other", other}], fn {_, usage} -> usage == 0 end)
  end

  defp segments([], _top), do: []

  defp segments(series, top) do
    {names, values} = Enum.unzip(series)
    gaps = @gap * (length(values) - 1)
    # A bar that is too low for its parts and gaps is drawn a bit higher.
    space = max(@height * Enum.sum(values) / top - gaps, @min_segment * length(values))
    last = List.last(names)

    {segments, _bottom} =
      names
      |> Enum.zip(share(values, space))
      |> Enum.map_reduce(@height, fn {name, height}, bottom ->
        y = bottom - height

        {%{harness: name, y: round_px(y), height: round_px(height), top?: name == last}, y - @gap}
      end)

    segments
  end

  # In proportion, but what would be too small to see gets its pixel from the others.
  defp share(values, space) do
    sum = Enum.sum(values)
    small? = &(&1 * space / sum < @min_segment)

    case Enum.count(values, small?) do
      0 ->
        Enum.map(values, &(&1 * space / sum))

      count ->
        large = values |> Enum.reject(small?) |> share(space - count * @min_segment)

        {heights, []} =
          Enum.map_reduce(values, large, fn value, large ->
            if small?.(value), do: {@min_segment, large}, else: {hd(large), tl(large)}
          end)

        heights
    end
  end

  defp round_px(value), do: Float.round(value / 1, 2)
end
