defmodule RexWebWeb.TokenUsageTable do
  @moduledoc "The numbers of each harness and each model in the token usage drawer."

  use Phoenix.Component

  alias RexWeb.TokenUsage.{Format, Summary}

  attr :rows, :list, required: true, doc: "see `RexWebWeb.WorkspaceLive.TokenUsagePanel`"

  def usage_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table id="token-usage-table" class="rex-usage-table w-full border-collapse tabular-nums">
        <caption class="sr-only">Usage for each harness. Now is in tokens per second.</caption>
        <thead>
          <tr>
            <th scope="col">Harness</th>
            <th scope="col" title="New input, tokens per second">Now ↑</th>
            <th scope="col" title="Output, tokens per second">Now ↓</th>
            <th scope="col">New input</th>
            <th scope="col">Output</th>
            <th scope="col">Cache reads</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <th scope="row">
              <span class="rex-usage-mark" data-usage-series={row.harness} aria-hidden="true" />
              {Summary.harness_name(row.harness)}
              <span :if={row.failing?} class="block text-[11px] font-normal rex-text-muted">
                incomplete
              </span>
            </th>
            <.number value={row.rate && row.rate.input} />
            <.number value={row.rate && row.rate.output} />
            <.number value={row.counts && row.counts.new_input} />
            <.number value={row.counts && row.counts.output} />
            <.number value={row.counts && row.counts.cache_read} />
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :rows, :list, required: true, doc: "see `RexWebWeb.WorkspaceLive.TokenUsagePanel`"

  def model_usage_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table
        id="token-usage-models-table"
        class="rex-usage-table w-full border-collapse tabular-nums"
      >
        <caption class="sr-only">Usage for each model.</caption>
        <thead>
          <tr>
            <th scope="col">Model</th>
            <th scope="col" title="New input and output">Total</th>
            <th scope="col">New input</th>
            <th scope="col">Output</th>
            <th scope="col">Cache reads</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @rows}>
            <th scope="row">
              <span class="rex-usage-mark" data-usage-series={row.series} aria-hidden="true" />
              {row.label}
              <span :if={row.failing?} class="block text-[11px] font-normal rex-text-muted">
                incomplete
              </span>
            </th>
            <.number value={row.counts && row.counts.usage} />
            <.number value={row.counts && row.counts.new_input} />
            <.number value={row.counts && row.counts.output} />
            <.number value={row.counts && row.counts.cache_read} />
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :value, :any, required: true

  defp number(assigns) do
    ~H"""
    <td title={@value && Format.exact(@value)}>
      {if @value, do: Format.short(@value), else: "–"}
    </td>
    """
  end
end
