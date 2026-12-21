defmodule RexWeb.ProgramStatus do
  @moduledoc false

  @priority [:error, :blocked, :working, :done, :idle]

  @doc "Summarizes the reported states for a pane or tab, with attention states first."
  def highest(states) do
    states = MapSet.new(states)
    Enum.find(@priority, &MapSet.member?(states, &1))
  end

  def summarize(records) do
    reports =
      for %RexEx.ProgramStatus{state: state, updated_at: at} <- Map.values(records),
          do: {state, at}

    latest(reports)
  end

  @doc "Uses the most recent report within a pane, with state priority for timestamp ties."
  def latest(reports) do
    states_by_time =
      Enum.group_by(reports, fn {_, at} -> timestamp(at) end, fn {state, _} -> state end)

    case Enum.max_by(states_by_time, &elem(&1, 0), fn -> nil end) do
      {_, states} -> highest(states)
      nil -> nil
    end
  end

  def from_string(state), do: Enum.find(@priority, &(Atom.to_string(&1) == state))

  def older?(%{updated_at: new}, %{updated_at: previous})
      when is_binary(new) and is_binary(previous),
      do: timestamp(new) < timestamp(previous)

  def older?(_, _), do: false

  defp timestamp(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _} -> DateTime.to_unix(time, :microsecond)
      _ -> 0
    end
  end

  defp timestamp(_), do: 0
end
