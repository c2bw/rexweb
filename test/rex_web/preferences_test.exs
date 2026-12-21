defmodule RexWeb.PreferencesTest do
  use ExUnit.Case, async: true

  alias RexWeb.Preferences

  test "validates preferences and rejects out-of-range or unallowlisted values" do
    assert {:ok, prefs} = Preferences.validate(Preferences.defaults())
    assert prefs["version"] == 2
    assert prefs["font_size"] == 14

    assert {:error, :unknown_theme} == Preferences.validate(%{"theme" => "nonexistent"})
    assert {:error, :invalid_font} == Preferences.validate(%{"font_family" => "url(evil.woff2)"})
    assert {:error, :invalid_font_size} == Preferences.validate(%{"font_size" => 99})
    assert {:error, :invalid_scrollback} == Preferences.validate(%{"scrollback" => 50_000})

    assert {:error, :invalid_custom_theme} ==
             Preferences.validate(%{"theme" => "custom", "custom_theme" => nil})
  end

  test "imports valid Ghostty theme as inert data and rejects CSS/script injection" do
    valid = """
    # Sample Ghostty theme
    background = 1e1e2e
    foreground = #cdd6f4
    cursor-color =
    selection-background = #585b70
    """

    assert {:ok, theme} = Preferences.import_ghostty_theme(valid)
    assert theme["background"] == "#1e1e2e"
    assert theme["foreground"] == "#cdd6f4"
    assert theme["cursor"] == "#cdd6f4"

    malicious = """
    background = expression(alert(1))
    foreground = #ffffff
    """

    assert {:error, :invalid_color} == Preferences.import_ghostty_theme(malicious)

    assert {:error, :theme_too_large} ==
             Preferences.import_ghostty_theme(String.duplicate("a", 9000))
  end

  test "safe_url? allows only http/https with host and blocks dangerous schemes" do
    assert Preferences.safe_url?("https://example.com/docs")
    assert Preferences.safe_url?("http://127.0.0.1:4000")
    refute Preferences.safe_url?("javascript:alert(1)")
    refute Preferences.safe_url?("data:text/html,<script>alert(1)</script>")
    refute Preferences.safe_url?("file:///etc/passwd")
    refute Preferences.safe_url?("")
  end
end
