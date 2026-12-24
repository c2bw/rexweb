defmodule RexWeb.PreferencesTest do
  use ExUnit.Case, async: true

  alias RexWeb.Preferences

  test "validates preferences and rejects out-of-range or unallowlisted values" do
    assert {:ok, prefs} = Preferences.validate(Preferences.defaults())
    assert prefs["version"] == 2
    assert prefs["font_size"] == 14
    assert prefs["sound_enabled"] == false
    assert prefs["sound_on_done"] == true
    assert prefs["sound_on_attention"] == true
    assert prefs["sound_scope"] == "always"
    assert prefs["sound_preset"] == "chime"
    assert prefs["sound_volume"] == 60

    assert {:ok, custom_sound} =
             Preferences.validate(%{
               "sound_enabled" => true,
               "sound_on_done" => false,
               "sound_on_attention" => true,
               "sound_scope" => "unfocused",
               "sound_preset" => "bell",
               "sound_volume" => 85
             })

    assert custom_sound["sound_enabled"] == true
    assert custom_sound["sound_on_done"] == false
    assert custom_sound["sound_scope"] == "unfocused"
    assert custom_sound["sound_preset"] == "bell"
    assert custom_sound["sound_volume"] == 85

    assert {:error, :unknown_theme} == Preferences.validate(%{"theme" => "nonexistent"})
    assert {:error, :invalid_font} == Preferences.validate(%{"font_family" => "url(evil.woff2)"})
    assert {:error, :invalid_font_size} == Preferences.validate(%{"font_size" => 99})
    assert {:error, :invalid_scrollback} == Preferences.validate(%{"scrollback" => 50_000})
    assert {:error, :invalid_sound_enabled} == Preferences.validate(%{"sound_enabled" => "yes"})
    assert {:error, :invalid_sound_on_done} == Preferences.validate(%{"sound_on_done" => 1})

    assert {:error, :invalid_sound_on_attention} ==
             Preferences.validate(%{"sound_on_attention" => "true"})

    assert {:error, :invalid_sound_scope} == Preferences.validate(%{"sound_scope" => "never"})
    assert {:error, :invalid_sound_preset} == Preferences.validate(%{"sound_preset" => "airhorn"})
    assert {:error, :invalid_sound_volume} == Preferences.validate(%{"sound_volume" => 150})
    assert {:error, :invalid_sound_volume} == Preferences.validate(%{"sound_volume" => -5})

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
