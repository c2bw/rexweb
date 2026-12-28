defmodule RexWeb.TokenUsage.Now do
  @moduledoc """
  What a token_flow is counting at this moment, checked.

  `rates` are tokens per second over the last 30 seconds. Here `input` is already new input,
  so it includes cache writes. `at` is the time of that host in Unix seconds.
  """

  alias RexWeb.TokenUsage.Reply

  @enforce_keys [:at, :rates, :readers, :store, :importing?]
  defstruct @enforce_keys

  @type rate :: %{input: float(), output: float()}
  @type t :: %__MODULE__{
          at: integer(),
          rates: Reply.by_harness(rate()),
          readers: Reply.by_harness(Reply.state()),
          store: Reply.state(),
          importing?: boolean()
        }

  # Far beyond any real rate, but still safe to add up and to print.
  @max_rate 1.0e12

  @doc "Checks the decoded JSON of `/v1/now`."
  @spec cast(term()) :: {:ok, t()} | :error
  def cast(%{"at" => at, "rates" => rates} = reply) do
    with true <- Reply.time?(at),
         {:ok, rates} <- Reply.by_harness(rates, &rate/1),
         {:ok, status} <- Reply.status(reply) do
      {:ok, struct!(__MODULE__, Map.merge(status, %{at: at, rates: rates}))}
    else
      _ -> :error
    end
  end

  def cast(_), do: :error

  defp rate(%{"input" => input, "output" => output}) do
    # Adding 0.0 makes a float of an integer, and 0.0 of -0.0.
    if rate?(input) and rate?(output),
      do: {:ok, %{input: input + 0.0, output: output + 0.0}},
      else: :error
  end

  defp rate(_), do: :error

  defp rate?(value), do: is_number(value) and value >= 0 and value <= @max_rate
end
