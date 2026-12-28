defmodule RexWeb.TokenUsage.Scheduler do
  @moduledoc """
  Chooses the next request of `RexWeb.TokenUsage.Service`, without any side effect.

  At most four requests run at once, and only one to each URL, so that a dead host takes
  one place at most. Hosts that didn't answer quickly the last time share all places but
  one, which is left for quick hosts. Among those that wait, hosts that answer come before
  new ones, and those before failing ones.

  A host is asked for its rates first. Usage waits while those are overdue, and isn't asked
  for at all while they fail. A slow host that answers does get its turn for usage.

  Many hosts that were quick and die at the same moment can still delay the others once.
  """

  alias RexWeb.TokenUsage.Settings

  @max_requests 4
  @max_slow_requests 3

  @type kind :: :now | String.t()
  @type fetch :: %{
          :result => :pending | {:ok, term()} | {:error, atom()},
          :due_at => integer(),
          :failures => non_neg_integer(),
          optional(atom()) => term()
        }

  @typedoc "`quick?` tells about the last answer, and is `nil` before the first."
  @type source :: %{
          :settings => Settings.t(),
          :quick? => boolean() | nil,
          :fetches => %{kind() => fetch()},
          optional(atom()) => term()
        }
  @type sources :: %{term() => source()}
  @type test :: %{:settings => Settings.t(), :since => integer(), optional(atom()) => term()}

  @type work :: %{
          sources: sources(),
          watched: [String.t()],
          tests: [test()],
          running: [%{url: String.t(), slow?: boolean(), started_at: integer()}],
          slow_ms: non_neg_integer(),
          head_start_ms: non_neg_integer()
        }

  @typedoc "Either `source`, the key of one, or `test` is set."
  @type request :: %{
          settings: Settings.t(),
          kind: kind(),
          source: term(),
          test: test() | nil,
          slow?: boolean()
        }

  @doc "The request to start now, or `nil`. Times are in milliseconds."
  @spec next(work(), integer()) :: request() | nil
  def next(%{running: running}, _now) when length(running) >= @max_requests, do: nil

  def next(work, now) do
    urls = Enum.map(work.running, & &1.url)

    slow =
      Enum.count(work.running, &(&1.slow? or now - &1.started_at >= work.slow_ms))

    (tests(work) ++ due(work, now))
    |> Enum.reject(fn {_order, request} ->
      request.settings.url in urls or (request.slow? and slow >= @max_slow_requests)
    end)
    |> Enum.min_by(&elem(&1, 0), fn -> {nil, nil} end)
    |> elem(1)
  end

  @doc "What is asked for again and again, whether or not it is due."
  @spec wanted(sources(), [String.t()]) :: [{term(), source(), kind(), fetch()}]
  def wanted(sources, watched) do
    for {key, source} <- sources,
        {kind, fetch} <- source.fetches,
        kind == :now or (kind in watched and answers?(source)),
        do: {key, source, kind, fetch}
  end

  defp tests(work) do
    for test <- work.tests do
      request = %{settings: test.settings, kind: :now, source: nil, test: test, slow?: true}
      {{0, test.since}, request}
    end
  end

  defp due(work, now) do
    for {key, source, kind, fetch} <- wanted(work.sources, work.watched),
        fetch.due_at <= now,
        # While a request runs, what it asks for stays due.
        kind == :now or source.fetches.now.due_at > now do
      request = %{
        settings: source.settings,
        kind: kind,
        source: key,
        test: nil,
        slow?: source.quick? != true
      }

      {{1, fetch.due_at + handicap(work, source, fetch)}, request}
    end
  end

  # A head start in time instead of fixed ranks, so that everyone gets a turn at last.
  defp handicap(work, source, fetch) do
    cond do
      failing?(source) or fetch.failures > 0 -> 2 * work.head_start_ms
      not answers?(source) -> work.head_start_ms
      true -> 0
    end
  end

  defp answers?(source), do: match?({:ok, _}, source.fetches.now.result)
  defp failing?(source), do: match?({:error, _}, source.fetches.now.result)
end
