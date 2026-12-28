defmodule RexWeb.TokenUsageFormatTest do
  use ExUnit.Case, async: true

  alias RexWeb.TokenUsage.Format

  test "shortens numbers to at most four characters or so" do
    for {number, text} <- [
          {0, "0"},
          {0.0, "0"},
          {1.0e-9, "<0.1"},
          {0.049, "<0.1"},
          {0.05, "0.1"},
          {0.4, "0.4"},
          {1, "1"},
          {3.04, "3"},
          {9.5, "9.5"},
          {9.94, "9.9"},
          {9.96, "10"},
          {10.4, "10"},
          {170.95, "171"},
          {999, "999"},
          {999.4, "999"},
          {999.6, "1k"},
          {1_000, "1k"},
          {1_049, "1k"},
          {1_234, "1.2k"},
          {9_960, "10k"},
          {12_400, "12.4k"},
          {99_940, "99.9k"},
          {99_960, "100k"},
          {124_000, "124k"},
          {999_499, "999k"},
          {999_500, "1M"},
          {1_200_000, "1.2M"},
          {999_999_999, "1B"},
          {1_200_000_000, "1.2B"},
          {124_000_000_000, "124B"},
          {1.0e12, "1T"},
          {5.0e15, "5000T"}
        ] do
      assert Format.short(number) == text, "#{number} gives #{Format.short(number)}"
    end
  end

  test "exact numbers have separators" do
    for {number, text} <- [
          {0, "0"},
          {999, "999"},
          {1_000, "1,000"},
          {1_234_567, "1,234,567"},
          {0.0, "0"},
          {151.26, "151.3"},
          {0.01, "<0.1"},
          {12_400.0, "12,400"}
        ],
        do: assert(Format.exact(number) == text)
  end
end
