defmodule RexWeb.TokenUsage.Summary do
  @moduledoc """
  Puts the usage of several hosts together for the drawer, without any side effect.

  The input is what a watcher gets from `RexWeb.TokenUsage.Service`: for each configured
  host its name, the `result` of its token_flow, its present `rates` (`nil` if unknown),
  and `same_as`: the id of another host with the same URL, or `nil`. Hosts with the same
  URL are counted once in `:all`.

  An entry can also hold `failing_readers`, the harnesses that the host of these `rates`
  couldn't read then. While there is one, a zero may only mean that, see `known/2`.
  """

  alias RexWeb.TokenUsage.{Counts, Now, Reply, Usage}

  @known_harnesses ~w(claude codex agy pi)
  # Seconds. Hosts are asked at different times, so short bars differ anyway.
  @min_clock_difference 120
  @no_counts %{new_input: 0, output: 0, cache_read: 0, usage: 0}
  @no_rate %{input: 0.0, output: 0.0}

  @type reason :: RexWeb.TokenUsage.Client.reason() | :token_unreadable
  @type entry(value) :: %{
          optional(:failing_readers) => [String.t()],
          name: String.t(),
          same_as: String.t() | nil,
          result: {:ok, value} | {:error, reason()} | :pending,
          rates: Reply.by_harness(Now.rate()) | nil
        }
  @type by_host(value) :: %{(host_id :: String.t()) => entry(value)}

  @type counts :: %{
          new_input: non_neg_integer(),
          output: non_neg_integer(),
          cache_read: non_neg_integer(),
          usage: non_neg_integer()
        }

  @typedoc "`harnesses` holds every harness of the summary, in the order to show them."
  @type per_harness(value) :: %{all: value, harnesses: [{String.t(), value}]}

  @type model :: {harness :: String.t(), name :: String.t()}

  @typedoc "`counted?` says whether another host with the same URL is counted instead."
  @type note ::
          %{
            kind: :no_answer,
            host: String.t(),
            reason: reason() | :pending,
            counted?: boolean()
          }
          | %{kind: :reader_failing, host: String.t(), harness: String.t(), reason: String.t()}
          | %{kind: :store_failing, host: String.t(), reason: String.t()}
          | %{kind: :importing, host: String.t()}
          | %{kind: :clock_differs, host: String.t()}

  @type t :: %{
          totals: per_harness(counts()) | nil,
          bars: [
            %{start: integer(), all: counts(), harnesses: [{String.t(), counts()}]}
          ],
          model_bars: [%{start: integer(), models: %{model() => counts()}}],
          without_models: [host :: String.t()],
          bar_seconds: pos_integer() | nil,
          rates: per_harness(Now.rate()) | nil,
          notes: [note()],
          complete?: boolean()
        }

  @doc """
  Sums the usage of all hosts, or of the host with this id.

  `totals` is `nil` when no host answered, and `rates` when none has a present rate, so
  that neither looks like zero. `complete?` is false when the numbers of a host are
  missing, also when there is no host with this id (any more). `host` in a note is the
  host's name.

  The chart shows the time that most hosts are in. Bars of a host whose clock is far from
  that are left out, but `totals` has them. If its newest bar is more than one bar and at
  least two minutes away from those of most others, it gets a note. With two hosts both do,
  as nobody knows which is right.

  `model_bars` has the same bars by model. `without_models` are the hosts whose token_flow
  is too old to report models, so that their usage is missing there.
  """
  @spec combine(by_host(Usage.t()), :all | String.t()) :: t()
  def combine(by_host, which) do
    groups = groups(by_host, which)
    # Of each URL the first host that answered, or `nil`.
    groups = for group <- groups, do: {group, Enum.find(group, &match?({:ok, _}, &1.result))}
    usages = for {_, %{result: {:ok, usage}}} <- groups, do: usage
    rates = groups |> Enum.map(&elem(&1, 0)) |> present_rates()
    harnesses = harnesses(usages, rates)
    chart = chart(usages)

    %{
      totals: unless(usages == [], do: usages |> Enum.map(& &1.totals) |> sum_counts(harnesses)),
      bars: if(chart, do: bars(chart, harnesses), else: []),
      model_bars: if(chart, do: model_bars(chart), else: []),
      without_models:
        for(
          {_, %{result: {:ok, usage}, name: name}} <- groups,
          Enum.any?(usage.bars, &is_nil(&1.models)),
          do: name
        ),
      bar_seconds: chart && chart.bar_seconds,
      rates: sum_rates(rates, harnesses),
      notes:
        for({group, counted} <- groups, entry <- group, do: notes(entry, counted, chart))
        |> Enum.concat(),
      complete?: length(usages) == length(groups) and (which == :all or groups != [])
    }
  end

  @doc """
  The present rate of all hosts together, or `nil` if there is none. A direction of it is
  `nil` if it is zero while a reader fails.
  """
  @spec rate(by_host(term())) :: %{input: float() | nil, output: float() | nil} | nil
  def rate(by_host) do
    with %{all: rate} <- by_host |> groups(:all) |> present_rates() |> sum_rates([]),
         do: known(rate, failing_readers(by_host, :all) != [])
  end

  @doc "The failing readers that count towards the present rate of these hosts."
  @spec failing_readers(by_host(term()), :all | String.t()) :: [String.t()]
  def failing_readers(by_host, which) do
    by_host
    |> groups(which)
    |> rated()
    |> Enum.flat_map(&Map.get(&1, :failing_readers, []))
    |> Enum.uniq()
  end

  @doc """
  Numbers to show. While a reader that would count towards them fails, a zero becomes
  `nil`, as it would look as if nothing was used.
  """
  @spec known(map() | nil, boolean()) :: map() | nil
  def known(numbers, true) when is_map(numbers),
    do: Map.new(numbers, fn {key, n} -> {key, if(n != 0, do: n)} end)

  def known(numbers, _failing?), do: numbers

  # Hosts with the same URL form a group, and groups and hosts are in the order of their ids.
  defp groups(by_host, :all) do
    by_host
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.group_by(fn {id, entry} -> entry.same_as || id end, &elem(&1, 1))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp groups(by_host, host_id), do: for({^host_id, entry} <- by_host, do: [entry])

  defp present_rates(groups), do: Enum.map(rated(groups), & &1.rates)

  # Of each group the host whose rate counts. One that answers has a newer rate than one
  # that fails now.
  defp rated(groups) do
    Enum.flat_map(groups, fn group ->
      group
      |> Enum.filter(& &1.rates)
      |> Enum.sort_by(&(not match?({:ok, _}, &1.result)))
      |> Enum.take(1)
    end)
  end

  # A harness that isn't installed is only shown if there are numbers for it.
  defp harnesses(usages, rates) do
    from_usages =
      Enum.flat_map(usages, fn usage ->
        installed = for {harness, state} <- usage.readers, state != :not_found, do: harness
        in_bars = Enum.flat_map(usage.bars, &Map.keys(&1.harnesses))
        installed ++ Map.keys(usage.totals) ++ in_bars
      end)

    (from_usages ++ Enum.flat_map(rates, &Map.keys/1)) |> Enum.uniq() |> order_harnesses()
  end

  @doc "Harnesses in the order to show them: known ones first."
  @spec order_harnesses([String.t()]) :: [String.t()]
  def order_harnesses(harnesses) do
    Enum.sort_by(
      harnesses,
      &{Enum.find_index(@known_harnesses, fn known -> known == &1 end), &1}
    )
  end

  @doc "Whether it has a name and a colour of its own."
  @spec known_harness?(String.t()) :: boolean()
  def known_harness?(harness), do: harness in @known_harnesses

  @doc false
  @spec no_counts() :: counts()
  def no_counts, do: @no_counts

  @doc "The name to show. One that RexWeb doesn't know is shown as it is."
  @spec harness_name(String.t()) :: String.t()
  def harness_name("claude"), do: "Claude"
  def harness_name("codex"), do: "Codex"
  def harness_name("agy"), do: "AGY"
  def harness_name("pi"), do: "Pi"
  def harness_name(other), do: other

  # The usages that the chart is made of, and its first and last start. Clocks can differ by
  # a bar, so there can be one more than each host has.
  defp chart(usages) do
    with [_ | _] = usages <- Enum.reject(usages, &(&1.bars == [])) do
      shape = &{&1.bar_seconds, Usage.bar_count(&1)}
      {{bar, count}, _} = usages |> Enum.frequencies_by(shape) |> Enum.max_by(&elem(&1, 1))
      usages = Enum.filter(usages, &(&1.bar_seconds == bar))
      newest = usages |> Enum.map(&newest/1) |> Enum.sort()

      # A single host can't move the one in the middle away from the majority. If that has
      # the newer of two starts that most have, the chart begins a bar earlier.
      middle = Enum.at(newest, div(length(newest) - 1, 2))
      fitting = fn last -> Enum.count(newest, &(&1 in last..(last + bar))) end
      last = Enum.max_by([middle, middle - bar], fitting)

      %{
        usages: usages,
        bar_seconds: bar,
        newest: newest,
        first: last - (count - 1) * bar,
        last: last + bar
      }
    else
      [] -> nil
    end
  end

  defp newest(usage), do: List.last(usage.bars).start

  defp bars(chart, harnesses) do
    for {start, bars} <- bars_by_start(chart),
        do: bars |> Enum.map(& &1.harnesses) |> sum_counts(harnesses) |> Map.put(:start, start)
  end

  defp model_bars(chart) do
    for {start, bars} <- bars_by_start(chart) do
      models =
        for bar <- bars, {harness, models} <- bar.models || %{}, {name, counts} <- models do
          {{harness, name}, shown_counts(counts)}
        end

      %{start: start, models: sum_by_key(models)}
    end
  end

  defp bars_by_start(%{first: first, last: last, bar_seconds: bar} = chart) do
    chart.usages
    |> Enum.flat_map(& &1.bars)
    |> Enum.filter(&(&1.start in first..last//bar))
    |> Enum.group_by(& &1.start)
    |> Enum.sort_by(&elem(&1, 0))
  end

  # Whether it is away from more of the others than it is close to.
  defp clock_differs?(%{bar_seconds: bar} = chart, usage) do
    away =
      Enum.count(chart.newest, fn other ->
        distance = abs(other - newest(usage))
        distance > bar and distance >= @min_clock_difference
      end)

    usage in chart.usages and away > length(chart.newest) - 1 - away
  end

  defp sum_counts(maps, harnesses) do
    sum(maps, harnesses, @no_counts, &shown_counts/1)
  end

  defp shown_counts(%Counts{} = counts) do
    %{
      new_input: Counts.new_input(counts),
      output: counts.output,
      cache_read: counts.cache_read,
      usage: Counts.usage(counts)
    }
  end

  defp sum_rates([], _harnesses), do: nil
  defp sum_rates(rates, harnesses), do: sum(rates, harnesses, @no_rate, & &1)

  defp sum(maps, harnesses, zero, to_map) do
    by_harness =
      sum_by_key(for map <- maps, {harness, value} <- map, do: {harness, to_map.(value)})

    %{
      all: by_harness |> Map.values() |> Enum.reduce(zero, &add/2),
      harnesses: Enum.map(harnesses, &{&1, Map.get(by_harness, &1, zero)})
    }
  end

  @doc false
  @spec sum_by_key([{key, map()}]) :: %{key => map()} when key: term()
  def sum_by_key(pairs) do
    Enum.reduce(pairs, %{}, fn {key, value}, acc ->
      Map.update(acc, key, value, &add(&1, value))
    end)
  end

  @doc false
  @spec add(map(), map()) :: map()
  def add(a, b), do: Map.merge(a, b, fn _key, x, y -> x + y end)

  # `counted` is the host of the same URL that is counted, or `nil`.
  defp notes(%{result: {:ok, usage}, name: name} = entry, entry, chart) do
    readers =
      for {harness, {:failing, reason}} <- Enum.sort(usage.readers),
          do: %{kind: :reader_failing, host: name, harness: harness, reason: reason}

    store =
      with {:failing, reason} <- usage.store,
           do: [%{kind: :store_failing, host: name, reason: reason}],
           else: (_ -> [])

    importing = if usage.importing?, do: [%{kind: :importing, host: name}], else: []

    clock =
      if usage.bars != [] and clock_differs?(chart, usage),
        do: [%{kind: :clock_differs, host: name}],
        else: []

    readers ++ store ++ importing ++ clock
  end

  # The same token_flow as one that is counted, so it would only repeat its notes.
  defp notes(%{result: {:ok, _}}, _counted, _chart), do: []

  defp notes(%{result: result, name: name}, counted, _chart) do
    reason = with {:error, reason} <- result, do: reason
    [%{kind: :no_answer, host: name, reason: reason, counted?: counted != nil}]
  end
end
