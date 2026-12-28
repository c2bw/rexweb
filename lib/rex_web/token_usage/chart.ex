defmodule RexWeb.TokenUsage.Chart do
  @moduledoc """
  The geometry of the usage charts, by harness and by model, without any side effect.

  Heights and `y` are in pixels from the top of the plot, `x` and `width` in percent of its
  width, so that the chart fits any drawer while gaps and text keep their size. The parts of
  a bar and the gaps between them are together as high as its usage.
  """

  alias RexWeb.TokenUsage.Summary

  @height 160
  @gap 2
  @min_segment 1
  # As many as there are colours for models.
  @model_slots 5
  # So there are two to five grid lines, with the one at zero.
  @max_steps 4

  @typedoc """
  What has a colour of its own: a harness, `"model-1"` to `"model-5"`, or `"other"` for
  what is drawn together.
  """
  @type series :: String.t()

  @typedoc "Which model has which of the colours."
  @type slots :: %{pos_integer() => Summary.model()}

  @type segment :: %{series: series(), y: float(), height: float(), top?: boolean()}

  @typedoc "`rows` are what the tooltip lists: all that have usage in this bar."
  @type bar :: %{
          start: integer(),
          stop: integer(),
          x: float(),
          width: float(),
          segments: [segment()],
          all: Summary.counts(),
          rows: [{series() | String.t(), label :: String.t(), Summary.counts()}],
          so_far?: boolean()
        }

  @type model_total :: %{
          model: Summary.model(),
          series: series(),
          label: String.t(),
          counts: Summary.counts()
        }

  @type t :: %{
          height: pos_integer(),
          bar_seconds: pos_integer(),
          grid: [%{value: non_neg_integer(), y: float()}],
          legend: [{series(), label :: String.t()}],
          totals: %{series() => non_neg_integer()} | nil,
          models: [model_total()] | nil,
          bars: [bar()]
        }

  @doc "The chart for the bars of `Summary.combine/2`, or `nil` if there is nothing to draw."
  @spec build([map()], pos_integer() | nil) :: t() | nil
  def build(bars, bar_seconds) do
    names = used_harnesses(bars)
    unknown = Enum.reject(names, &Summary.known_harness?/1)
    # One is drawn under its own name.
    folded = if length(unknown) > 1, do: unknown, else: []

    bars =
      for bar <- bars do
        rows =
          for {name, counts} <- bar.harnesses, do: {name, Summary.harness_name(name), counts}

        %{start: bar.start, all: bar.all, rows: rows, series: series(bar.harnesses, folded)}
      end

    draw(bars, bar_seconds, legend(names, folded), nil, nil)
  end

  @doc """
  The chart for the `model_bars` of `Summary.combine/2`, or `nil`.

  The models with the most usage in the whole timeframe have a colour of their own, and the
  others are drawn together. `slots` are those of the chart before, or `%{}`: a model keeps
  its colour as long as it is among the first.
  """
  @spec build_models([map()], pos_integer() | nil, slots()) :: {t() | nil, slots()}
  def build_models(bars, bar_seconds, slots) do
    totals = bars |> Enum.flat_map(& &1.models) |> Summary.sum_by_key()

    ranked =
      for {model, %{usage: usage}} when usage > 0 <- totals, do: {model, usage}

    ranked = Enum.sort_by(ranked, fn {model, usage} -> {-usage, model} end)
    {top, rest} = ranked |> Enum.map(&elem(&1, 0)) |> Enum.split(@model_slots)
    slots = slots(slots, top)
    series = Map.new(slots, fn {slot, model} -> {model, "model-#{slot}"} end)
    own = for model <- top, do: {series[model], model_label(model, totals)}
    legend = own ++ other_models(rest, totals)

    bars =
      for bar <- bars do
        by_series =
          bar.models
          |> Enum.map(fn {model, counts} ->
            {if(model in top, do: series[model], else: "other"), counts}
          end)
          |> Summary.sum_by_key()

        rows =
          for {name, label} <- legend,
              counts = by_series[name],
              do: {name, label, counts}

        %{
          start: bar.start,
          all: Enum.reduce(bar.models, Summary.no_counts(), &Summary.add(elem(&1, 1), &2)),
          rows: rows,
          series: for({name, _, %{usage: usage}} when usage > 0 <- rows, do: {name, usage})
        }
      end

    by_series =
      ranked
      |> Enum.map(fn {model, usage} -> {Map.get(series, model, "other"), usage} end)
      |> Enum.reduce(%{}, fn {name, usage}, sums ->
        Map.update(sums, name, usage, &(&1 + usage))
      end)

    models =
      totals
      |> Enum.filter(fn {_model, %{usage: usage, cache_read: cache_read}} ->
        usage + cache_read > 0
      end)
      |> Enum.sort_by(fn {model, %{usage: usage, cache_read: cache_read}} ->
        {-usage, -cache_read, model}
      end)
      |> Enum.map(fn {model, counts} ->
        %{
          model: model,
          series: if(model in top, do: series[model], else: "other"),
          label: model_label(model, totals),
          counts: counts
        }
      end)

    {draw(bars, bar_seconds, legend, by_series, models), slots}
  end

  # A model that comes new takes a free colour, or else that of one no longer drawn.
  defp slots(slots, top) do
    held = Map.values(slots)

    Enum.reduce(top -- held, slots, fn model, slots ->
      free = Enum.find(1..@model_slots, &(not is_map_key(slots, &1)))
      left = Enum.find(1..@model_slots, &(slots[&1] not in top))
      Map.put(slots, free || left, model)
    end)
  end

  defp other_models([], _totals), do: []
  defp other_models([model], totals), do: [{"other", model_label(model, totals)}]
  defp other_models(models, _totals), do: [{"other", "Other (#{length(models)} models)"}]

  # With the harness where the name alone doesn't tell.
  defp model_label({harness, name}, totals) do
    shared? = Enum.any?(totals, fn {{other, n}, _} -> n == name and other != harness end)

    cond do
      name == "unknown" -> "Unknown (#{Summary.harness_name(harness)})"
      shared? -> "#{name} (#{Summary.harness_name(harness)})"
      true -> name
    end
  end

  # Each bar has its `series` with their usage, from the bottom up.
  defp draw(bars, bar_seconds, legend, totals, models) do
    case bars |> Enum.map(& &1.all.usage) |> Enum.max(fn -> 0 end) do
      0 ->
        nil

      highest ->
        step = step(highest)
        steps = ceil_div(highest, step)

        %{
          height: @height,
          bar_seconds: bar_seconds,
          grid:
            for(
              n <- 0..steps,
              do: %{value: n * step, y: round_px(@height - @height * n / steps)}
            ),
          legend: legend,
          totals: totals,
          models: models,
          bars: place(bars, bar_seconds, step * steps)
        }
    end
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

  defp place(bars, bar_seconds, top) do
    by_start = Map.new(bars, &{&1.start, &1})
    first = hd(bars).start
    last = List.last(bars).start
    count = div(last - first, bar_seconds) + 1

    for index <- 0..(count - 1) do
      start = first + index * bar_seconds
      bar = by_start[start] || %{all: Summary.no_counts(), rows: [], series: []}

      %{
        start: start,
        stop: start + bar_seconds,
        x: Float.round(100 * index / count, 4),
        width: Float.round(100 / count, 4),
        segments: segments(bar.series, top),
        all: bar.all,
        rows: Enum.filter(bar.rows, fn {_, _, counts} -> counts.usage > 0 end),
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

        {%{series: name, y: round_px(y), height: round_px(height), top?: name == last}, y - @gap}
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
