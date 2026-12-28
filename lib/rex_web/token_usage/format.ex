defmodule RexWeb.TokenUsage.Format do
  @moduledoc "Short numbers for the token usage in the top bar and the drawer."

  @units ["", "k", "M", "B", "T"]

  @doc """
  Such as `0.4`, `171`, `12.4k`, `124k` or `1.2M`. A number above 0 never looks like 0.
  """
  @spec short(number()) :: String.t()
  def short(number) when number == 0, do: "0"
  def short(number) when number > 0 and number < 0.05, do: "<0.1"
  def short(number) when number > 0, do: short(number, @units)

  defp short(number, [unit | larger]) do
    # Below 10, and with a unit below 100, there is one decimal.
    rounded =
      if number < if(unit == "", do: 10, else: 100),
        do: Float.round(number / 1, 1),
        else: round(number)

    cond do
      rounded >= 1_000 and larger != [] -> short(number / 1_000, larger)
      rounded == trunc(rounded) -> "#{trunc(rounded)}#{unit}"
      true -> "#{rounded}#{unit}"
    end
  end
end
