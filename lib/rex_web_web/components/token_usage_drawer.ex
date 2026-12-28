defmodule RexWebWeb.TokenUsageDrawer do
  @moduledoc """
  The token usage of all hosts: the button in the top bar with the present rate, and the
  drawer that it opens.
  """

  use Phoenix.Component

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

  attr :open, :boolean, required: true
  attr :now, :any, required: true, doc: "see `RexWebWeb.WorkspaceLive.TokenUsageRate`"

  attr :down?, :boolean, default: false, doc: "whether the service is down"

  def token_usage_drawer(assigns) do
    ~H"""
    <div
      :if={@open}
      id="token-usage-drawer"
      tabindex="-1"
      data-dismiss-event="close_panel"
      role="dialog"
      aria-modal="true"
      aria-labelledby="token-usage-heading"
      class="rex-backdrop fixed inset-0 z-50 backdrop-blur-sm flex justify-end"
    >
      <div class="rex-drawer-panel rex-sidebar flex h-full w-full max-w-md flex-col border-l text-xs">
        <div class="rex-panel-header flex shrink-0 items-center justify-between gap-3 border-b px-5 py-3.5">
          <h2 id="token-usage-heading" class="text-sm font-semibold">Token usage</h2>
          <button
            type="button"
            phx-click="close_panel"
            data-overlay-focus
            class="rex-control min-h-7 rounded-lg px-2.5 cursor-pointer"
          >
            Close
          </button>
        </div>

        <div
          id="token-usage-scroll"
          data-preserve-scroll
          class="min-h-0 flex-1 space-y-5 overflow-y-auto p-5"
        >
          <div :if={is_nil(@now)} class="rex-card rounded-xl px-4 py-6 text-center space-y-3">
            <p>No host has a token_flow address yet. Add one in Hosts &amp; Activity.</p>
            <button
              type="button"
              phx-click="open_panel"
              phx-value-panel="activity"
              class="rex-primary min-h-8 rounded-lg px-3 cursor-pointer"
            >
              Open Hosts &amp; Activity
            </button>
          </div>

          <p :if={@down?} class="rex-card rounded-xl px-4 py-6 text-center">
            Token usage isn't available right now.
          </p>

          <section
            :if={@now && not @down?}
            aria-labelledby="token-usage-now-heading"
            class="space-y-2"
          >
            <h3
              id="token-usage-now-heading"
              class="text-xs font-semibold uppercase tracking-wider rex-text-muted"
            >
              Now (last minute)
            </h3>
            <p class="flex items-baseline gap-3 text-lg font-semibold">
              <span class="tabular-nums">
                <span aria-hidden="true">↑</span>
                <span class="sr-only">In:</span>
                {number(@now, :input)}
              </span>
              <span class="tabular-nums">
                <span aria-hidden="true">↓</span>
                <span class="sr-only">Out:</span>
                {number(@now, :output)}
              </span>
              <span class="text-xs font-normal rex-text-muted">tok/s</span>
            </p>
          </section>
        </div>
      </div>
    </div>
    """
  end

  defp number(:unknown, _direction), do: "–"
  defp number(now, direction), do: Map.fetch!(now, direction)

  defp label(:unknown), do: "Token usage: no rates yet. Open details."

  defp label(now),
    do: "Token usage: #{now.input} tokens per second in, #{now.output} out. Open details."
end
