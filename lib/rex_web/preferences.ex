defmodule RexWeb.Preferences do
  @moduledoc """
  Versioned browser-local appearance preferences, curated palettes, and inert
  Ghostty/JSON theme import/export (M12).

  Security invariants:
  - Pure data validation only: no Lua, CSS injection, remote fonts, or dynamic imports.
  - Only allowlisted font families, bounded numeric ranges, and validated `#rrggbb` colors.
  - Never stores credentials, tokens, or terminal history.
  """

  @max_theme_bytes 8_192
  @hex_color ~r/^#[0-9a-fA-F]{6}$/

  @allowed_fonts [
    "monospace",
    "JetBrains Mono",
    "Fira Code",
    "Cascadia Code",
    "IBM Plex Mono",
    "SF Mono",
    "Menlo",
    "Consolas"
  ]

  @allowed_cursor_styles ["block", "bar", "underline"]
  @allowed_sound_presets ["chime", "bell", "soft"]
  @allowed_sound_scopes ["always", "unfocused"]

  @curated_themes %{
    "dark" => %{
      "name" => "RexWeb Dark",
      "background" => "#111519",
      "foreground" => "#e6ecef",
      "cursor" => "#63d4aa",
      "selectionBackground" => "#26333d"
    },
    "light" => %{
      "name" => "RexWeb Light",
      "background" => "#fcfdfd",
      "foreground" => "#162220",
      "cursor" => "#167d5b",
      "selectionBackground" => "#d2e5dd"
    },
    "high-contrast" => %{
      "name" => "High Contrast",
      "background" => "#000000",
      "foreground" => "#ffffff",
      "cursor" => "#facc15",
      "selectionBackground" => "#1d4ed8"
    },
    "nordic" => %{
      "name" => "Nordic Slate",
      "background" => "#191e29",
      "foreground" => "#eceff4",
      "cursor" => "#88c0d0",
      "selectionBackground" => "#344156"
    }
  }

  @spec defaults() :: map()
  def defaults do
    %{
      "version" => 2,
      "theme" => "dark",
      "font_family" => "monospace",
      "font_size" => 14,
      "line_height" => 1.2,
      "cursor_style" => "block",
      "cursor_blink" => true,
      "scrollback" => 5000,
      "custom_theme" => nil,
      "sound_enabled" => false,
      "sound_on_done" => true,
      "sound_on_attention" => true,
      "sound_scope" => "always",
      "sound_preset" => "chime",
      "sound_volume" => 60
    }
  end

  @spec curated_themes() :: map()
  def curated_themes, do: @curated_themes

  @spec allowed_fonts() :: [String.t()]
  def allowed_fonts, do: @allowed_fonts

  @spec allowed_sound_presets() :: [String.t()]
  def allowed_sound_presets, do: @allowed_sound_presets

  @spec allowed_sound_scopes() :: [String.t()]
  def allowed_sound_scopes, do: @allowed_sound_scopes

  @spec validate(map()) :: {:ok, map()} | {:error, atom()}
  def validate(prefs) when is_map(prefs) do
    theme = Map.get(prefs, "theme", "dark")
    font = Map.get(prefs, "font_family", "monospace")
    size = Map.get(prefs, "font_size", 14)
    lh = Map.get(prefs, "line_height", 1.2)
    cursor = Map.get(prefs, "cursor_style", "block")
    blink = Map.get(prefs, "cursor_blink", true)
    scrollback = Map.get(prefs, "scrollback", 5000)
    sound_enabled = Map.get(prefs, "sound_enabled", false)
    sound_on_done = Map.get(prefs, "sound_on_done", true)
    sound_on_attention = Map.get(prefs, "sound_on_attention", true)
    sound_scope = Map.get(prefs, "sound_scope", "always")
    sound_preset = Map.get(prefs, "sound_preset", "chime")
    sound_volume = Map.get(prefs, "sound_volume", 60)

    cond do
      not (theme == "custom" or Map.has_key?(@curated_themes, theme)) ->
        {:error, :unknown_theme}

      font not in @allowed_fonts ->
        {:error, :invalid_font}

      not (is_integer(size) and size >= 11 and size <= 22) ->
        {:error, :invalid_font_size}

      not (is_number(lh) and lh >= 1.0 and lh <= 1.8) ->
        {:error, :invalid_line_height}

      cursor not in @allowed_cursor_styles ->
        {:error, :invalid_cursor_style}

      not is_boolean(blink) ->
        {:error, :invalid_cursor_blink}

      not (is_integer(scrollback) and scrollback >= 0 and scrollback <= 20_000) ->
        {:error, :invalid_scrollback}

      not is_boolean(sound_enabled) ->
        {:error, :invalid_sound_enabled}

      not is_boolean(sound_on_done) ->
        {:error, :invalid_sound_on_done}

      not is_boolean(sound_on_attention) ->
        {:error, :invalid_sound_on_attention}

      sound_scope not in @allowed_sound_scopes ->
        {:error, :invalid_sound_scope}

      sound_preset not in @allowed_sound_presets ->
        {:error, :invalid_sound_preset}

      not (is_integer(sound_volume) and sound_volume >= 0 and sound_volume <= 100) ->
        {:error, :invalid_sound_volume}

      true ->
        case validate_custom_theme(Map.get(prefs, "custom_theme")) do
          {:ok, nil} when theme == "custom" ->
            {:error, :invalid_custom_theme}

          {:ok, custom_theme} ->
            {:ok,
             %{
               "version" => 2,
               "theme" => theme,
               "font_family" => font,
               "font_size" => size,
               "line_height" => Float.round(lh * 1.0, 2),
               "cursor_style" => cursor,
               "cursor_blink" => blink,
               "scrollback" => scrollback,
               "custom_theme" => custom_theme,
               "sound_enabled" => sound_enabled,
               "sound_on_done" => sound_on_done,
               "sound_on_attention" => sound_on_attention,
               "sound_scope" => sound_scope,
               "sound_preset" => sound_preset,
               "sound_volume" => sound_volume
             }}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def validate(_), do: {:error, :invalid_preferences}

  @doc """
  Parses an inert Ghostty `key = value` theme file into a validated xterm theme
  map. Rejects oversized inputs and non-hex color values.
  """
  @spec import_ghostty_theme(String.t()) :: {:ok, map()} | {:error, atom()}
  def import_ghostty_theme(text) when is_binary(text) and byte_size(text) <= @max_theme_bytes do
    if not String.valid?(text) do
      {:error, :invalid_theme}
    else
      parsed =
        text
        |> String.split(~r/\r?\n/, trim: true)
        |> Enum.reduce(%{}, fn line, acc ->
          trimmed = String.trim(line)

          if trimmed == "" or String.starts_with?(trimmed, "#") do
            acc
          else
            case String.split(trimmed, "=", parts: 2) do
              [k, v] -> Map.put(acc, String.trim(k), String.trim(v))
              _ -> acc
            end
          end
        end)

      with {:ok, bg} <- validate_hex(Map.get(parsed, "background")),
           {:ok, fg} <- validate_hex(Map.get(parsed, "foreground")),
           {:ok, cursor} <- validate_optional_hex(Map.get(parsed, "cursor-color"), fg),
           {:ok, sel} <- validate_optional_hex(Map.get(parsed, "selection-background"), "#334155") do
        {:ok,
         %{
           "name" => "Imported Ghostty Theme",
           "background" => bg,
           "foreground" => fg,
           "cursor" => cursor,
           "selectionBackground" => sel
         }}
      end
    end
  end

  def import_ghostty_theme(text) when is_binary(text), do: {:error, :theme_too_large}
  def import_ghostty_theme(_), do: {:error, :invalid_theme}

  @doc """
  Validates a terminal link URL for safe explicit user navigation.
  Allows only `https://` and `http://` schemes; blocks `javascript:`, `data:`,
  `file:`, and malformed URIs.
  """
  @spec safe_url?(String.t()) :: boolean()
  def safe_url?(url) when is_binary(url) and byte_size(url) <= 2048 do
    case URI.parse(String.trim(url)) do
      %URI{scheme: scheme, host: host}
      when scheme in ["https", "http"] and is_binary(host) and byte_size(host) > 0 ->
        true

      _ ->
        false
    end
  end

  def safe_url?(_), do: false

  defp validate_hex(val) when is_binary(val) do
    normalized = if String.starts_with?(val, "#"), do: val, else: "##{val}"

    if Regex.match?(@hex_color, normalized),
      do: {:ok, String.downcase(normalized)},
      else: {:error, :invalid_color}
  end

  defp validate_hex(_), do: {:error, :missing_required_color}

  defp validate_optional_hex(nil, fallback), do: {:ok, fallback}
  defp validate_optional_hex("", fallback), do: {:ok, fallback}
  defp validate_optional_hex(val, _fallback), do: validate_hex(val)

  defp validate_custom_theme(nil), do: {:ok, nil}

  defp validate_custom_theme(theme) when is_map(theme) do
    with {:ok, bg} <- validate_hex(Map.get(theme, "background")),
         {:ok, fg} <- validate_hex(Map.get(theme, "foreground")),
         {:ok, cursor} <- validate_optional_hex(Map.get(theme, "cursor"), fg),
         {:ok, sel} <- validate_optional_hex(Map.get(theme, "selectionBackground"), "#334155") do
      name =
        case Map.get(theme, "name") do
          n when is_binary(n) and byte_size(n) <= 80 -> n
          _ -> "Custom Theme"
        end

      {:ok,
       %{
         "name" => name,
         "background" => bg,
         "foreground" => fg,
         "cursor" => cursor,
         "selectionBackground" => sel
       }}
    end
  end

  defp validate_custom_theme(_), do: {:error, :invalid_custom_theme}
end
