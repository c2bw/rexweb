defmodule RexWeb.TokenUsage.Counts do
  @moduledoc """
  The tokens of one harness, and what RexWeb shows of them: new input is what was sent for
  the first time, and usage is that plus the output. Cache reads belong to neither.
  """

  alias RexWeb.TokenUsage.Reply

  @enforce_keys [:input, :cache_write, :cache_read, :output]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          input: non_neg_integer(),
          cache_write: non_neg_integer(),
          cache_read: non_neg_integer(),
          output: non_neg_integer()
        }

  # token_flow stores 64-bit integers.
  @max 2 ** 63 - 1

  @spec new_input(t()) :: non_neg_integer()
  def new_input(%__MODULE__{input: input, cache_write: cache_write}), do: input + cache_write

  @spec usage(t()) :: non_neg_integer()
  def usage(%__MODULE__{} = counts), do: new_input(counts) + counts.output

  @doc false
  @spec cast(term()) :: {:ok, t()} | :error
  def cast(%{"input" => input, "cache_write" => write, "cache_read" => read, "output" => output}) do
    if Enum.all?([input, write, read, output], &Reply.integer_in?(&1, 0, @max)) do
      {:ok, %__MODULE__{input: input, cache_write: write, cache_read: read, output: output}}
    else
      :error
    end
  end

  def cast(_), do: :error
end
