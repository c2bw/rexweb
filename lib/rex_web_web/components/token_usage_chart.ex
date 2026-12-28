defmodule RexWebWeb.TokenUsageChart do
  @moduledoc """
  A usage chart with its legend, by harness or by model, drawn as SVG from `RexWeb.TokenUsage.Chart`.

  It is complete without JavaScript, with times in UTC. `UsageChartHook` adds the tooltip,
  moves between the bars with the keyboard, and turns times into those of the browser where
  an element has `data-usage-time`. Bars of six hours and more follow UTC, as token_flow
  stores them that way.
  """

  use Phoenix.Component

  alias RexWeb.TokenUsage.{Format, Summary}

  @hour 3_600
  @day 86_400
  # Above the plot, so that the highest label isn't cut off.
  @headroom 8
  @radius 4

  attr :id, :string, required: true
  attr :by, :string, required: true, doc: "what the bars are made of, such as `harness`"
  attr :chart, :any, required: true, doc: "see `RexWeb.TokenUsage.Chart`, or `nil`"
  attr :chart_range, :string, required: true, doc: "the timeframe of the chart"
  attr :range, :string, required: true, doc: "the selected timeframe"
  attr :loading?, :boolean, required: true
  attr :total, :any, required: true
  attr :failing?, :boolean, required: true, doc: "whether a reader of these hosts fails"
  slot :inner_block

  def usage_chart(assigns) do
    ~H"""
    <section aria-labelledby={"#{@id}-heading"} class="space-y-3">
      <div>
        <h3 id={"#{@id}-heading"} class="mb-1.5 font-semibold">Usage by {@by}</h3>
        <.chart {assigns} />
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  defp chart(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="UsageChartHook"
      data-range={@chart_range}
      class="relative min-h-40"
    >
      <.plot
        :if={@chart}
        id={@id}
        by={@by}
        chart={@chart}
        range={@chart_range}
        inert={@loading?}
        failing?={@failing?}
      />
      <p :if={!@chart && !@loading?} class="flex min-h-40 items-center justify-center rex-text-muted">
        {nothing(@total)}
      </p>
      <p
        :if={@loading?}
        role="status"
        class="absolute inset-0 flex items-center justify-center rex-text-secondary"
      >
        <span class="rex-badge rounded-md px-2.5 py-1">Loading {@range}…</span>
      </p>
      <div id={"#{@id}-tooltip"} data-usage-tooltip phx-update="ignore" aria-hidden="true"></div>
    </div>
    """
  end

  defp nothing(total) when total == nil or total.usage == nil,
    do: "No numbers right now. The notes below say why."

  defp nothing(%{usage: 0}), do: "No usage in this timeframe."
  defp nothing(_total), do: "There are no bars for this timeframe."

  attr :id, :string, required: true
  attr :by, :string, required: true
  attr :chart, :map, required: true
  attr :range, :string, required: true
  attr :inert, :boolean, required: true
  attr :failing?, :boolean, required: true

  defp plot(assigns) do
    %{bars: bars, bar_seconds: bar_seconds, height: height} = assigns.chart

    assigns =
      assign(assigns,
        kind: time_kind(bar_seconds),
        first: hd(bars),
        middle: Enum.at(bars, div(length(bars), 2)),
        newest: List.last(bars).start,
        unit: unit(bar_seconds),
        plot_height: height,
        # One more for the line at zero.
        svg_height: height + @headroom + 1,
        headroom: @headroom
      )

    ~H"""
    <div inert={@inert} class={@inert && "opacity-35"}>
      <div data-usage-legend class="mb-2 flex flex-wrap gap-x-3.5 gap-y-1 rex-text-secondary">
        <span :for={{series, label, total} <- legend_items(@chart)} class="break-all">
          <span class="rex-usage-mark" data-usage-series={series} aria-hidden="true" />{label}
          <span
            :if={total}
            class="font-semibold tabular-nums"
            title={"#{Format.exact(total)} tokens"}
          >
            {Format.short(total)}
          </span>
        </span>
        <span class="ml-auto rex-text-muted">Tokens per {@unit}</span>
      </div>

      <div class="flex">
        <svg width="38" height={@svg_height} class="shrink-0 overflow-visible" aria-hidden="true">
          <text
            :for={line <- @chart.grid}
            x="32"
            y={line.y + @headroom}
            dy="0.32em"
            text-anchor="end"
            class="rex-usage-axis"
          >
            {Format.short(line.value)}
          </text>
        </svg>
        <svg
          data-usage-plot
          data-usage-kind={@kind}
          width="100%"
          height={@svg_height}
          role="group"
          aria-label={"Tokens per #{@unit} in the last #{@range}, stacked by #{@by}. The arrow keys move between the bars. The table below has the totals."}
          class="min-w-0 flex-1 touch-pan-y"
        >
          <g transform={"translate(0 #{@headroom})"}>
            <line
              :for={line <- @chart.grid}
              x1="0"
              x2="100%"
              y1={line.y + 0.5}
              y2={line.y + 0.5}
              stroke="var(--rex-border)"
            />
            <.bar
              :for={bar <- @chart.bars}
              :key={bar.start}
              id={"#{@id}-bar-#{bar.start}"}
              bar={bar}
              newest={@newest}
              kind={@kind}
              height={@plot_height}
              failing?={@failing?}
            />
          </g>
        </svg>
      </div>

      <div class="ml-[38px] mt-1 rex-usage-axis">
        <div data-usage-axis class="grid grid-cols-3">
          <.axis_time at={@first.start} kind={@kind} bar_seconds={@chart.bar_seconds} />
          <span class="text-center">
            <.axis_time at={@middle.start} kind={@kind} bar_seconds={@chart.bar_seconds} />
          </span>
          <span class="text-right">now</span>
        </div>
        <p :if={!@kind} class="text-right">UTC days</p>
      </div>
    </div>
    """
  end

  defp legend_items(%{models: models}) when is_list(models) do
    for %{series: series, label: label, counts: %{usage: usage}} when usage > 0 <- models,
        do: {series, label, usage}
  end

  defp legend_items(%{legend: legend}) do
    for {series, label} <- legend, do: {series, label, nil}
  end

  attr :id, :string, required: true
  attr :bar, :map, required: true
  attr :newest, :integer, required: true
  attr :kind, :string, required: true
  attr :height, :integer, required: true
  attr :failing?, :boolean, required: true

  # The nested SVGs cut off what is outside: the bar has its own percent, and the rounded
  # rectangle at the top loses its lower corners.
  defp bar(assigns) do
    %{bar: bar, kind: kind} = assigns
    all = Summary.known(bar.all, assigns.failing?)

    assigns =
      assign(assigns,
        span: span(bar, kind),
        summary: summary(bar, all),
        details: details(bar, all),
        segments: bar.segments,
        radius: @radius
      )

    ~H"""
    <g
      id={@id}
      data-usage-bar
      data-start={iso(@bar.start)}
      data-stop={iso(@bar.stop)}
      data-span={@span}
      data-summary={@summary}
      data-details={@details}
      tabindex={if @bar.start == @newest, do: "0", else: "-1"}
      role="img"
      aria-label={@span <> @summary}
    >
      <rect
        class="rex-usage-hit"
        x={"#{@bar.x}%"}
        width={"#{@bar.width}%"}
        y="0"
        height={@height}
      />
      <svg x={"#{@bar.x}%"} width={"#{@bar.width}%"} y="0" height={@height}>
        <%= for segment <- @segments do %>
          <rect
            :if={!segment.top?}
            data-usage-series={segment.series}
            class="rex-usage-segment"
            x="10%"
            width="80%"
            y={segment.y}
            height={segment.height}
          />
          <svg :if={segment.top?} width="100%" y={segment.y} height={segment.height}>
            <rect
              data-usage-series={segment.series}
              class="rex-usage-segment"
              x="10%"
              width="80%"
              y="0"
              height={segment.height + @radius}
              rx={min(@radius, segment.height)}
            />
          </svg>
        <% end %>
      </svg>
    </g>
    """
  end

  # As JSON, since the hook builds the tooltip from text only. In `all` a number is `nil`
  # where zero may only mean that a reader fails.
  defp details(bar, all) do
    Jason.encode!(%{
      rows:
        for {series, label, counts} <- bar.rows do
          [series, label, Format.short(counts.usage)]
        end,
      total: short(all.usage),
      input: short(all.new_input),
      output: short(all.output),
      cache_read: short(all.cache_read),
      so_far: bar.so_far?
    })
  end

  defp summary(bar, all) do
    rows =
      Enum.map_join(bar.rows, ", ", fn {_, label, counts} ->
        "#{label} #{Format.short(counts.usage)}"
      end)

    Enum.join([
      if(bar.so_far?, do: ", so far: ", else: ": "),
      "#{short(all.usage)} tokens. ",
      if(rows != "", do: rows <> ". "),
      "New input #{short(all.new_input)}, output #{short(all.output)}, ",
      "cache reads #{short(all.cache_read)}."
    ])
  end

  defp short(nil), do: "–"
  defp short(number), do: Format.short(number)

  ## Times

  # What the hook makes of a time, or `nil` where it stays in UTC.
  defp time_kind(bar_seconds) when bar_seconds < 60, do: "second"
  defp time_kind(bar_seconds) when bar_seconds < @hour, do: "minute"
  defp time_kind(bar_seconds) when bar_seconds < 6 * @hour, do: "hour"
  defp time_kind(_bar_seconds), do: nil

  attr :at, :integer, required: true
  attr :kind, :string, required: true
  attr :bar_seconds, :integer, required: true

  defp axis_time(assigns) do
    ~H"""
    <time datetime={iso(@at)} data-usage-time={@kind}>{axis_text(@at, @kind, @bar_seconds)}</time>
    """
  end

  defp axis_text(at, nil, bar_seconds) when bar_seconds < @day, do: format(at, "%b %-d, %H:%M")
  defp axis_text(at, nil, bar_seconds) when bar_seconds > @day, do: format(at, "%b %Y")
  defp axis_text(at, nil, _day), do: format(at, "%b %-d")
  defp axis_text(at, kind, _), do: clock(at, kind) <> " UTC"

  defp span(%{start: start, stop: stop}, nil) when stop - start < @day,
    do: "#{format(start, "%b %-d, %H:%M")} – #{format(stop, "%H:%M")} UTC"

  defp span(%{start: start, stop: stop}, nil) when stop - start > @day,
    do: "#{format(start, "%b %-d")} – #{format(stop - @day, "%b %-d, %Y")}"

  defp span(%{start: start}, nil), do: format(start, "%b %-d")
  defp span(bar, kind), do: "#{clock(bar.start, kind)} – #{clock(bar.stop, kind)} UTC"

  defp clock(at, "second"), do: format(at, "%H:%M:%S")
  defp clock(at, _kind), do: format(at, "%H:%M")

  defp format(at, pattern), do: at |> DateTime.from_unix!() |> Calendar.strftime(pattern)
  defp iso(at), do: at |> DateTime.from_unix!() |> DateTime.to_iso8601()

  # Such as "minute", "2 min" or "6 hours".
  defp unit(seconds) do
    {size, one, many} =
      Enum.find(
        [{7 * @day, "week", "weeks"}, {@day, "day", "days"}, {@hour, "hour", "hours"}] ++
          [{60, "minute", "min"}, {1, "second", "s"}],
        fn {size, _, _} -> rem(seconds, size) == 0 end
      )

    if seconds == size, do: one, else: "#{div(seconds, size)} #{many}"
  end
end
