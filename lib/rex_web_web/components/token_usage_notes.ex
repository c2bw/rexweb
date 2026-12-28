defmodule RexWebWeb.TokenUsageNotes do
  @moduledoc "What is missing in the token usage drawer and why, one plain line for each."

  use Phoenix.Component

  alias RexWeb.TokenUsage.Summary

  # Those that need another name than their own.
  @reasons %{"enospc" => "disk full", "eacces" => "no permission", "enoent" => "not found"}

  attr :notes, :list, required: true

  def usage_notes(assigns) do
    ~H"""
    <section id="token-usage-notes" aria-labelledby="token-usage-notes-heading" class="space-y-1.5">
      <h3 id="token-usage-notes-heading" class="rex-text-muted">Notes</h3>
      <ul class="space-y-1.5 rex-text-secondary">
        <li :for={line <- lines(@notes)} class="break-words">{line}</li>
      </ul>
      <.open_hosts
        :if={Enum.any?(@notes, &token_needed?/1)}
        class="rex-control min-h-8 rounded-lg px-2.5 lg:min-h-7 cursor-pointer"
      />
    </section>
    """
  end

  attr :class, :string, required: true

  def open_hosts(assigns) do
    ~H"""
    <button type="button" phx-click="open_panel" phx-value-panel="activity" class={@class}>
      Open Hosts &amp; Activity
    </button>
    """
  end

  defp token_needed?(note), do: note[:reason] in [:unauthorized, :token_unreadable]

  defp lines(notes) do
    {clocks, notes} = Enum.split_with(notes, &(&1.kind == :clock_differs))
    Enum.map(notes, &line/1) ++ clock_line(Enum.map(clocks, & &1.host))
  end

  defp line(%{kind: :no_answer} = note) do
    missing = if note.counted?, do: ".", else: ", so its usage is missing."
    no_answer(note.reason, note.host, missing)
  end

  defp line(%{kind: :reader_failing} = note) do
    harness = Summary.harness_name(note.harness)
    "#{harness} on #{note.host} can't be read (#{reason(note.reason)})."
  end

  defp line(%{kind: :store_failing} = note),
    do: "token_flow on #{note.host} can't store new counts (#{reason(note.reason)})."

  defp line(%{kind: :importing, host: host}),
    do: "#{host} is still importing older usage."

  defp no_answer(:pending, host, _), do: "Still waiting for the usage of #{host}."

  defp no_answer(:unauthorized, host, _),
    do: "token_flow on #{host} refuses the token. Enter it again in Hosts & Activity."

  defp no_answer(:token_unreadable, host, _),
    do: "The saved token of #{host} can't be read any more. Enter it again in Hosts & Activity."

  defp no_answer(:unavailable, host, missing),
    do: "token_flow on #{host} isn't ready or isn't running#{missing}"

  defp no_answer(:tls, host, missing), do: "The certificate of #{host} isn't trusted#{missing}"

  defp no_answer(reason, host, missing) when reason in [:not_token_flow, :too_large],
    do: "Something other than token_flow answers for #{host}#{missing}"

  defp no_answer(_reason, host, missing), do: "#{host} doesn't answer#{missing}"

  defp clock_line([]), do: []

  defp clock_line([host]),
    do: ["The clock of #{host} differs, so the chart may leave out some of its usage."]

  defp clock_line(hosts) do
    {last, others} = List.pop_at(hosts, -1)
    names = "#{Enum.join(others, ", ")} and #{last}"
    ["The clocks of #{names} differ, so the chart may leave out some of their usage."]
  end

  defp reason(reason), do: @reasons[reason] || String.replace(reason, "_", " ")
end
