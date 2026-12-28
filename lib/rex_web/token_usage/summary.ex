defmodule RexWeb.TokenUsage.Summary do
  @moduledoc """
  Puts the usage of several hosts together for the drawer, without any side effect.

  The input is what a watcher gets from `RexWeb.TokenUsage.Service`: for each configured
  host its name, the `result` of its token_flow, its present `rates` (`nil` if unknown),
  and `same_as`: the id of another host with the same URL, or `nil`. Hosts with the same
  URL are counted once in `:all`.
  """

  alias RexWeb.TokenUsage.{Counts, Now, Reply, Usage}

  @known_harnesses ~w(claude codex agy pi)
  @no_counts %{new_input: 0, output: 0, cache_read: 0, usage: 0}
  @no_rate %{input: 0.0, output: 0.0}

  @type reason :: RexWeb.TokenUsage.Client.reason() | :token_unreadable
  @type entry(value) :: %{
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

  @type note ::
          %{kind: :no_answer, host: String.t(), reason: reason() | :pending}
          | %{kind: :reader_failing, host: String.t(), harness: String.t(), reason: String.t()}
          | %{kind: :store_failing, host: String.t(), reason: String.t()}
          | %{kind: :importing, host: String.t()}

  @type t :: %{
          totals: per_harness(counts()) | nil,
          bars: [
            %{start: integer(), all: counts(), harnesses: [{String.t(), counts()}]}
          ],
          bar_seconds: pos_integer() | nil,
          rates: per_harness(Now.rate()) | nil,
          notes: [note()],
          complete?: boolean()
        }

  @doc """
  Sums the usage of all hosts, or of the host with this id.

  `totals` is `nil` when no host answered, and `rates` when none has a present rate, so
  that neither looks like zero. `complete?` is false when the numbers of a host are
  missing. `host` in a note is the host's name.
  """
  @spec combine(by_host(Usage.t()), :all | String.t()) :: t()
  def combine(by_host, which) do
    groups = groups(by_host, which)
    # Of each URL the first host that answered.
    counted =
      for group <- groups, entry = Enum.find(group, &match?({:ok, _}, &1.result)), do: entry

    usages = for %{result: {:ok, usage}} <- counted, do: usage
    rates = present_rates(groups)
    harnesses = harnesses(usages, rates)

    %{
      totals: unless(usages == [], do: usages |> Enum.map(& &1.totals) |> sum_counts(harnesses)),
      bars: bars(usages, harnesses),
      bar_seconds: usages |> Enum.map(& &1.bar_seconds) |> Enum.max(fn -> nil end),
      rates: sum_rates(rates, harnesses),
      notes: groups |> Enum.concat() |> Enum.flat_map(&notes(&1, &1 in counted)),
      complete?: length(counted) == length(groups)
    }
  end

  @doc "The present rate of all hosts together, or `nil` if there is none."
  @spec rate(by_host(term())) :: Now.rate() | nil
  def rate(by_host) do
    with %{all: rate} <- by_host |> groups(:all) |> present_rates() |> sum_rates([]), do: rate
  end

  # Hosts with the same URL form a group, and groups and hosts are in the order of their ids.
  defp groups(by_host, :all) do
    by_host
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.group_by(fn {id, entry} -> entry.same_as || id end, &elem(&1, 1))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp groups(by_host, host_id), do: for({^host_id, entry} <- by_host, do: [entry])

  # A host that answers has a newer rate than one that fails now.
  defp present_rates(groups) do
    for group <- groups,
        %{rates: rates} <-
          group
          |> Enum.filter(& &1.rates)
          |> Enum.sort_by(&(not match?({:ok, _}, &1.result)))
          |> Enum.take(1),
        do: rates
  end

  # A harness that isn't installed is only shown if there are numbers for it.
  defp harnesses(usages, rates) do
    from_usages =
      Enum.flat_map(usages, fn usage ->
        installed = for {harness, state} <- usage.readers, state != :not_found, do: harness
        in_bars = Enum.flat_map(usage.bars, &Map.keys(&1.harnesses))
        installed ++ Map.keys(usage.totals) ++ in_bars
      end)

    (from_usages ++ Enum.flat_map(rates, &Map.keys/1))
    |> Enum.uniq()
    |> Enum.sort_by(&{Enum.find_index(@known_harnesses, fn known -> known == &1 end), &1})
  end

  # The clocks of hosts can differ by a bar, so there can be one more than each host has.
  defp bars([], _harnesses), do: []

  defp bars(usages, harnesses) do
    count = usages |> Enum.map(&Usage.bar_count/1) |> Enum.max()

    usages
    |> Enum.flat_map(& &1.bars)
    |> Enum.group_by(& &1.start, & &1.harnesses)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(-(count + 1))
    |> Enum.map(fn {start, counts} ->
      counts |> sum_counts(harnesses) |> Map.put(:start, start)
    end)
  end

  defp sum_counts(maps, harnesses) do
    sum(maps, harnesses, @no_counts, fn %Counts{} = counts ->
      %{
        new_input: Counts.new_input(counts),
        output: counts.output,
        cache_read: counts.cache_read,
        usage: Counts.usage(counts)
      }
    end)
  end

  defp sum_rates([], _harnesses), do: nil
  defp sum_rates(rates, harnesses), do: sum(rates, harnesses, @no_rate, & &1)

  defp sum(maps, harnesses, zero, to_map) do
    by_harness =
      maps
      |> Enum.concat()
      |> Enum.reduce(%{}, fn {harness, value}, acc ->
        value = to_map.(value)
        Map.update(acc, harness, value, &add(&1, value))
      end)

    %{
      all: by_harness |> Map.values() |> Enum.reduce(zero, &add/2),
      harnesses: Enum.map(harnesses, &{&1, Map.get(by_harness, &1, zero)})
    }
  end

  defp add(a, b), do: Map.merge(a, b, fn _key, x, y -> x + y end)

  defp notes(%{result: {:ok, usage}, name: name}, true) do
    readers =
      for {harness, {:failing, reason}} <- Enum.sort(usage.readers),
          do: %{kind: :reader_failing, host: name, harness: harness, reason: reason}

    store =
      with {:failing, reason} <- usage.store,
           do: [%{kind: :store_failing, host: name, reason: reason}],
           else: (_ -> [])

    readers ++ store ++ if(usage.importing?, do: [%{kind: :importing, host: name}], else: [])
  end

  # The same token_flow as one that is counted, so it would only repeat its notes.
  defp notes(%{result: {:ok, _}}, false), do: []
  defp notes(%{result: :pending} = entry, _), do: [no_answer(entry, :pending)]
  defp notes(%{result: {:error, reason}} = entry, _), do: [no_answer(entry, reason)]

  defp no_answer(entry, reason), do: %{kind: :no_answer, host: entry.name, reason: reason}
end
