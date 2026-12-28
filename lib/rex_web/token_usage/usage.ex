defmodule RexWeb.TokenUsage.Usage do
  @moduledoc """
  The tokens that a token_flow counted in a range of time, checked.

  Times are in Unix seconds. The bars are in order and lie within `from` and `to`, where
  `to` is the end of the newest bar. A harness can be missing in a bar.
  Its `models` are `nil` if this token_flow is too old to report them.
  """

  alias RexWeb.TokenUsage.{Counts, Reply}

  @ranges ~w(5m 30m 1h 6h 24h 7d 30d 1y)
  @seconds %{
    "5m" => 300,
    "30m" => 1_800,
    "1h" => 3_600,
    "6h" => 21_600,
    "24h" => 86_400,
    "7d" => 7 * 86_400,
    "30d" => 30 * 86_400,
    "1y" => 365 * 86_400
  }
  @max_bars 400

  @enforce_keys [:range, :from, :to, :bar_seconds, :totals, :bars, :readers, :store, :importing?]
  defstruct @enforce_keys

  # As token_flow names a model that it doesn't know.
  @unknown_model "unknown"
  @max_model_bytes 255

  @type models :: Reply.by_harness([{model :: String.t(), Counts.t()}])
  @type bar :: %{
          start: integer(),
          harnesses: Reply.by_harness(Counts.t()),
          models: models() | nil
        }
  @type t :: %__MODULE__{
          range: String.t(),
          from: integer(),
          to: integer(),
          bar_seconds: pos_integer(),
          totals: Reply.by_harness(Counts.t()),
          bars: [bar()],
          readers: Reply.by_harness(Reply.state()),
          store: Reply.state(),
          importing?: boolean()
        }

  @doc "The ranges that token_flow knows, the shortest first."
  @spec ranges() :: [String.t()]
  def ranges, do: @ranges

  @doc "The number of bars that fit in the range, whether or not all of them were sent."
  @spec bar_count(t()) :: pos_integer()
  def bar_count(%__MODULE__{} = usage),
    do: min(ceil((usage.to - usage.from) / usage.bar_seconds), @max_bars)

  @doc "Checks the decoded JSON of `/v1/usage` for the range that was asked for."
  @spec cast(term(), String.t()) :: {:ok, t()} | :error
  def cast(
        %{
          "range" => range,
          "from" => from,
          "to" => to,
          "bar_seconds" => bar_seconds,
          "totals" => totals,
          "bars" => bars
        } = reply,
        range
      ) do
    with true <- Reply.time?(from) and Reply.time?(to) and plausible?(to - from, range),
         true <- Reply.integer_in?(bar_seconds, 1, to - from),
         {:ok, totals} <- Reply.by_harness(totals, &Counts.cast/1),
         true <- is_list(bars) and length(bars) <= @max_bars,
         {:ok, bars} <- cast_bars(bars, from, to - bar_seconds, []),
         {:ok, status} <- Reply.status(reply) do
      usage = %{
        range: range,
        from: from,
        to: to,
        bar_seconds: bar_seconds,
        totals: totals,
        bars: bars
      }

      {:ok, struct!(__MODULE__, Map.merge(status, usage))}
    else
      _ -> :error
    end
  end

  def cast(_reply, _range), do: :error

  # Whole bars make it a bit longer or shorter. Its place in time isn't checked, as clocks
  # can be wrong.
  defp plausible?(seconds, range) do
    expected = Map.fetch!(@seconds, range)
    Reply.integer_in?(seconds, div(expected, 2), 2 * expected)
  end

  # `earliest` moves on with each bar, so that they are in order and none comes twice.
  defp cast_bars([], _earliest, _latest, acc), do: {:ok, Enum.reverse(acc)}

  defp cast_bars(
         [%{"start" => start, "harnesses" => harnesses} = bar | rest],
         earliest,
         latest,
         acc
       )
       when is_integer(start) and start >= earliest and start <= latest do
    with {:ok, harnesses} <- Reply.by_harness(harnesses, &Counts.cast/1),
         {:ok, models} <- cast_models(bar["models"]) do
      bar = %{start: start, harnesses: harnesses, models: models}
      cast_bars(rest, start + 1, latest, [bar | acc])
    end
  end

  defp cast_bars(_, _, _, _), do: :error

  defp cast_models(nil), do: {:ok, nil}
  defp cast_models(models), do: Reply.by_harness(models, &cast_model_list(&1, []))

  defp cast_model_list([], acc), do: {:ok, Enum.reverse(acc)}

  defp cast_model_list([%{"model" => model} = counts | rest], acc) when is_binary(model) do
    with {:ok, counts} <- Counts.cast(counts),
         do: cast_model_list(rest, [{model_name(model), counts} | acc])
  end

  defp cast_model_list(_, _), do: :error

  # The name comes from the files of a harness, so an odd one mustn't cost the numbers. It
  # must not have control characters, or invisible ones that change the direction of text.
  defp model_name(name) do
    if name != "" and byte_size(name) <= @max_model_bytes and
         not String.match?(name, ~r/[\p{C}\p{Zl}\p{Zp}]/u),
       do: name,
       else: @unknown_model
  end
end
