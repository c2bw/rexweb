defmodule RexWebWeb.TokenUsageDrawer do
  @moduledoc """
  The token usage of all hosts: the button in the top bar with the present rate, and the
  drawer that it opens.
  """

  use Phoenix.Component

  import RexWebWeb.{TokenUsageChart, TokenUsageNotes, TokenUsageTable}

  alias RexWeb.TokenUsage.{Format, Usage}

  attr :now, :any, required: true, doc: "see `RexWebWeb.WorkspaceLive.TokenUsageRate`"

  attr :pills, :integer, default: 0, doc: "how many activity pills need space beside it"

  # It changes every few seconds, so it must not be a live region.
  def token_usage_button(assigns) do
    ~H"""
    <button
      :if={@now}
      type="button"
      phx-click="open_panel"
      phx-value-panel="token_usage"
      id="open-token-usage"
      aria-haspopup="dialog"
      aria-label={label(@now)}
      title={label(@now)}
      class={[
        "rex-quiet-control items-center gap-1.5 min-h-8 rounded-md px-2 py-1 lg:min-h-7 whitespace-nowrap cursor-pointer",
        button_display(@pills)
      ]}
    >
      <span class="tabular-nums"><span aria-hidden="true">↑</span> {number(@now, :input)}</span>
      <span class="tabular-nums"><span aria-hidden="true">↓</span> {number(@now, :output)}</span>
      <span class={unit_display(@pills)}>tok/s</span>
    </button>
    """
  end

  # Where the top bar has no space left, first the unit goes and then the button. From `lg`
  # on there are more buttons beside it, so it can be tighter there than just below.
  defp button_display(0), do: "hidden sm:inline-flex"
  defp button_display(1), do: "hidden md:inline-flex"
  defp button_display(_), do: "hidden min-[850px]:max-lg:inline-flex xl:inline-flex"

  defp unit_display(0), do: "hidden md:inline"
  defp unit_display(_), do: "hidden xl:inline"

  defp number(:unknown, _direction), do: "–"
  defp number(now, direction), do: Map.fetch!(now, direction) || "–"

  defp label(:unknown), do: "Token usage: no rates yet. Open details."

  defp label(now),
    do:
      "Token usage: #{now.input || "unknown"} tokens per second in, " <>
        "#{now.output || "unknown"} out. Open details."

  attr :view, :any, required: true, doc: "see `RexWebWeb.WorkspaceLive.TokenUsagePanel`"

  # A tooltip in it takes the first Escape, see `UsageChartHook`.
  def token_usage_drawer(assigns) do
    ~H"""
    <div
      id="token-usage-drawer"
      tabindex="-1"
      data-dismiss-event="close_panel"
      data-escape-scope
      role="dialog"
      aria-modal="true"
      aria-labelledby="token-usage-heading"
      class="rex-backdrop fixed inset-0 z-50 backdrop-blur-sm flex justify-end"
    >
      <div class="rex-drawer-panel rex-sidebar flex h-full w-full max-w-md flex-col border-l text-xs">
        <div class="rex-panel-header flex shrink-0 items-center gap-2 border-b px-5 py-3.5">
          <h2 id="token-usage-heading" class="mr-auto shrink-0 text-sm font-semibold">
            Token usage
          </h2>
          <.host_form :if={is_map(@view)} hosts={@view.hosts} host={@view.host} />
          <button
            type="button"
            phx-click="close_panel"
            data-overlay-focus
            class="rex-control min-h-7 shrink-0 rounded-lg px-2.5 cursor-pointer"
          >
            Close
          </button>
        </div>

        <div
          id="token-usage-scroll"
          data-preserve-scroll
          class="min-h-0 flex-1 space-y-4 overflow-y-auto p-5"
        >
          <div :if={@view == :no_host} class="rex-card rounded-xl px-4 py-6 text-center space-y-3">
            <p>No host has a token_flow address yet. Add one in Hosts &amp; Activity.</p>
            <.open_hosts class="rex-primary min-h-8 rounded-lg px-3 cursor-pointer" />
          </div>

          <p :if={@view == :down} class="rex-card rounded-xl px-4 py-6 text-center">
            Token usage isn't available right now.
          </p>

          <%= if is_map(@view) do %>
            <.range_form range={@view.range} />
            <div class="flex flex-wrap gap-x-7 gap-y-3">
              <.now rate={@view.rate} />
              <.total range={@view.range} total={@view.total} missing={@view.missing} />
            </div>
            <.usage_chart
              id="token-usage-chart"
              by="harness"
              chart={@view.chart}
              chart_range={@view.chart_range}
              range={@view.range}
              loading?={@view.loading?}
              total={@view.total}
              failing?={@view.chart_failing?}
            >
              <.usage_table :if={@view.rows != []} rows={@view.rows} />
            </.usage_chart>
            <.usage_chart
              :if={@view.chart && @view.model_chart}
              id="token-usage-models"
              by="model"
              chart={@view.model_chart}
              chart_range={@view.chart_range}
              range={@view.range}
              loading?={@view.loading?}
              total={@view.total}
              failing?={@view.chart_failing?}
            >
              <.model_usage_table :if={@view.model_rows != []} rows={@view.model_rows} />
            </.usage_chart>
            <p
              :if={@view.chart && @view.without_models != []}
              id="token-usage-without-models"
              class="rex-text-muted"
            >
              {without_models(@view.without_models)}
            </p>
            <.usage_notes :if={@view.notes != []} notes={@view.notes} />
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  defp without_models(hosts),
    do:
      "Update token_flow on #{Enum.join(hosts, ", ")} to see the usage by model. " <>
        "It is too old to report that."

  attr :hosts, :list, required: true
  attr :host, :any, required: true

  defp host_form(assigns) do
    ~H"""
    <form :if={length(@hosts) > 1} id="token-usage-host-form" phx-change="select_token_usage_host">
      <select
        id="token-usage-host"
        name="host"
        aria-label="Host"
        class="rex-input min-h-7 w-full max-w-44 truncate rounded-lg px-2"
      >
        <option value="" selected={@host == :all}>All hosts</option>
        <option :for={{id, name} <- @hosts} value={id} selected={@host == id}>{name}</option>
      </select>
    </form>
    """
  end

  attr :range, :string, required: true

  defp range_form(assigns) do
    assigns = assign(assigns, :ranges, Usage.ranges())

    ~H"""
    <form id="token-usage-range-form" phx-change="select_token_usage_range">
      <fieldset class="flex gap-1">
        <legend class="sr-only">Timeframe</legend>
        <label
          :for={range <- @ranges}
          class="rex-usage-range flex min-h-8 min-w-0 flex-1 items-center justify-center rounded-md lg:min-h-7"
        >
          <input
            type="radio"
            id={"token-usage-range-#{range}"}
            name="range"
            value={range}
            checked={range == @range}
            class="sr-only"
          />
          {range}
        </label>
      </fieldset>
    </form>
    """
  end

  attr :rate, :any, required: true

  defp now(assigns) do
    ~H"""
    <section id="token-usage-now" aria-labelledby="token-usage-now-heading">
      <h3 id="token-usage-now-heading" class="rex-text-muted">Now (last 30 s)</h3>
      <p class="flex items-baseline gap-2 text-xl font-semibold">
        <span title={rate_title(@rate, :input)}>
          <span aria-hidden="true">↑</span>
          <span class="sr-only">In:</span>
          {rate(@rate, :input)}
        </span>
        <span title={rate_title(@rate, :output)}>
          <span aria-hidden="true">↓</span>
          <span class="sr-only">Out:</span>
          {rate(@rate, :output)}
        </span>
        <span class="text-xs font-normal rex-text-muted">tok/s</span>
      </p>
    </section>
    """
  end

  defp rate(rate, direction), do: short(rate && rate[direction])

  defp rate_title(rate, direction) do
    value = rate && rate[direction]
    value && "#{Format.exact(value)} tokens per second"
  end

  defp short(nil), do: "–"
  defp short(value), do: Format.short(value)

  attr :range, :string, required: true
  attr :total, :any, required: true
  attr :missing, :atom, required: true

  defp total(assigns) do
    assigns = assign(assigns, :usage, assigns.total && assigns.total.usage)

    ~H"""
    <section id="token-usage-total" aria-labelledby="token-usage-total-heading" class="min-w-0">
      <h3 id="token-usage-total-heading" class="rex-text-muted">Last {@range}</h3>
      <p class="flex flex-wrap items-baseline gap-x-2">
        <span class="text-xl font-semibold" title={@usage && "#{Format.exact(@usage)} tokens"}>
          {short(@usage)}
        </span>
        <span class="rex-text-muted">tokens</span>
        <span
          :if={@missing}
          title="The notes below say what is missing"
          class={[
            "rounded px-1.5 text-[11px]",
            if(@missing == :pending, do: "rex-badge", else: "rex-badge-warn")
          ]}
        >
          {if @missing == :pending, do: "Still loading", else: "Incomplete"}
        </span>
      </p>
      <p class="rex-text-secondary">
        <.part total={@total} field={:new_input} /> new input ·
        <.part total={@total} field={:output} /> output
      </p>
    </section>
    """
  end

  attr :total, :any, required: true
  attr :field, :atom, required: true

  defp part(assigns) do
    assigns = assign(assigns, :value, assigns.total && assigns.total[assigns.field])

    ~H"""
    <span title={@value && Format.exact(@value)}>{short(@value)}</span>
    """
  end
end
