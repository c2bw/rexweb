defmodule RexWeb.Actions.Keymap do
  @moduledoc """
  Browser-safe keyboard binding model, conflict detector, inert JSON
  import/export, and read-only Rex server keymap preview (M9).

  Design invariants:
  - Never captures browser-reserved shortcuts (Ctrl+W, Ctrl+T, Ctrl+N, Ctrl+R, Ctrl+L, F12).
  - Never executes Lua or arbitrary scripts from imported keymaps or Rex server config.
  - Never silently remaps unknown native Rex actions to destructive web actions.
  """

  alias RexWeb.Actions.Registry

  @max_import_bytes 16_384

  @reserved_shortcuts MapSet.new([
                        "Ctrl+W",
                        "Ctrl+T",
                        "Ctrl+N",
                        "Ctrl+R",
                        "Ctrl+L",
                        "Ctrl+Shift+I",
                        "Ctrl+Shift+J",
                        "F12",
                        "Meta+W",
                        "Meta+T",
                        "Meta+N",
                        "Meta+R",
                        "Meta+L",
                        "Meta+Q"
                      ])

  @default_bindings [
    %{combo: "Ctrl+Shift+P", action_id: "palette.toggle", context: :global, prefix: nil},
    %{
      combo: "Alt+Shift+M",
      action_id: "workspace.focus_controls",
      context: :workspace,
      prefix: nil
    },
    %{combo: "Alt+Shift+N", action_id: "session.create", context: :workspace, prefix: nil},
    %{combo: "Alt+Shift+T", action_id: "window.create", context: :workspace, prefix: nil},
    %{combo: "Alt+]", action_id: "window.next", context: :workspace, prefix: nil},
    %{combo: "Alt+[", action_id: "window.prev", context: :workspace, prefix: nil},
    %{combo: "Alt+Shift+D", action_id: "pane.split_right", context: :terminal, prefix: nil},
    %{combo: "Alt+Shift+E", action_id: "pane.split_down", context: :terminal, prefix: nil},
    %{combo: "Alt+.", action_id: "pane.focus_next", context: :workspace, prefix: nil},
    %{combo: "Alt+,", action_id: "pane.focus_prev", context: :workspace, prefix: nil},
    %{combo: "Alt+Shift+H", action_id: "pane.focus_left", context: :workspace, prefix: nil},
    %{combo: "Alt+Shift+L", action_id: "pane.focus_right", context: :workspace, prefix: nil},
    %{combo: "Alt+Shift+K", action_id: "pane.focus_up", context: :workspace, prefix: nil},
    %{combo: "Alt+Shift+J", action_id: "pane.focus_down", context: :workspace, prefix: nil},
    %{combo: "Alt+Shift+Z", action_id: "pane.zoom", context: :terminal, prefix: nil},
    %{combo: "Alt+Shift+F", action_id: "pane.search", context: :terminal, prefix: nil},
    %{combo: "Alt+Shift+C", action_id: "pane.copy_mode", context: :terminal, prefix: nil},
    %{combo: "Ctrl+Shift+U", action_id: "workspace.undo_close", context: :workspace, prefix: nil},
    %{combo: "Alt+=", action_id: "pane.resize_grow", context: :terminal, prefix: nil},
    %{combo: "Alt+-", action_id: "pane.resize_shrink", context: :terminal, prefix: nil},
    # Prefix sequence mode: Ctrl+Shift+X followed by a single key
    %{combo: "d", action_id: "pane.split_right", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "e", action_id: "pane.split_down", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "z", action_id: "pane.zoom", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "t", action_id: "window.create", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "n", action_id: "window.next", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "p", action_id: "window.prev", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "f", action_id: "pane.search", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "c", action_id: "pane.copy_mode", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "h", action_id: "pane.focus_left", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "j", action_id: "pane.focus_down", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "k", action_id: "pane.focus_up", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "l", action_id: "pane.focus_right", context: :workspace, prefix: "Ctrl+Shift+X"},
    %{combo: "u", action_id: "workspace.undo_close", context: :workspace, prefix: "Ctrl+Shift+X"}
  ]

  @rex_action_map %{
    "client.palette.toggle" => {"palette.toggle", :verified},
    "session.new" => {"session.create", :verified},
    "session.rename" => {"session.rename", :verified},
    "session.undo_close" => {"workspace.undo_close", :verified},
    "client.tab.new" => {"window.create", :verified},
    "client.tab.next" => {"window.next", :verified},
    "client.tab.previous" => {"window.prev", :verified},
    "pane.split.right" => {"pane.split_right", :verified},
    "pane.split.down" => {"pane.split_down", :verified},
    "pane.zoom" => {"pane.zoom", :verified},
    "pane.focus.left" => {"pane.focus_left", :verified},
    "pane.focus.right" => {"pane.focus_right", :verified},
    "pane.focus.up" => {"pane.focus_up", :verified},
    "pane.focus.down" => {"pane.focus_down", :verified},
    "find.toggle" => {"pane.search", :partial},
    "pane.copy_mode" => {"pane.copy_mode", :partial}
  }

  @default_prefix "Ctrl+Shift+X"

  @spec defaults() :: [map()]
  def defaults, do: @default_bindings

  @spec normalize_combo(String.t()) :: {:ok, String.t()} | {:error, :invalid_combo}
  def normalize_combo(combo) when is_binary(combo) do
    trimmed = String.trim(combo)

    if trimmed == "" or byte_size(trimmed) > 32 or not String.valid?(trimmed) or
         Regex.match?(~r/[\x00-\x1F\x7F]/, trimmed) do
      {:error, :invalid_combo}
    else
      parts = trimmed |> String.split("+") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

      case Enum.reverse(parts) do
        [key_raw | rev_mods] ->
          with {:ok, mods} <- parse_modifiers(Enum.reverse(rev_mods)),
               {:ok, key} <- normalize_key(key_raw, mods) do
            ordered = Enum.filter(["Ctrl", "Alt", "Shift", "Meta"], &MapSet.member?(mods, &1))

            cond do
              ordered == [] and not Regex.match?(~r/^F([1-9]|1[0-9]|2[0-4])$/, key) ->
                {:error, :invalid_combo}

              ordered == ["Shift"] and not Regex.match?(~r/^F([1-9]|1[0-9]|2[0-4])$/, key) ->
                {:error, :invalid_combo}

              true ->
                canonical = if ordered == [], do: key, else: Enum.join(ordered ++ [key], "+")
                {:ok, canonical}
            end
          end

        _ ->
          {:error, :invalid_combo}
      end
    end
  end

  def normalize_combo(_), do: {:error, :invalid_combo}

  defp parse_modifiers(mods) do
    Enum.reduce_while(mods, {:ok, MapSet.new()}, fn mod, {:ok, acc} ->
      case String.downcase(mod) do
        m when m in ["ctrl", "control"] -> {:cont, {:ok, MapSet.put(acc, "Ctrl")}}
        m when m in ["alt", "option"] -> {:cont, {:ok, MapSet.put(acc, "Alt")}}
        "shift" -> {:cont, {:ok, MapSet.put(acc, "Shift")}}
        m when m in ["meta", "cmd", "super"] -> {:cont, {:ok, MapSet.put(acc, "Meta")}}
        _ -> {:halt, {:error, :invalid_combo}}
      end
    end)
  end

  defp normalize_key(key, mods) do
    cond do
      Regex.match?(~r/^[Ff]([1-9]|1[0-9]|2[0-4])$/, key) ->
        {:ok, String.upcase(key)}

      String.length(key) == 1 and Regex.match?(~r/^[A-Za-z]$/, key) ->
        {:ok, if(MapSet.size(mods) > 0, do: String.upcase(key), else: key)}

      String.length(key) == 1 and key != " " ->
        {:ok, key}

      key in [
        "ArrowUp",
        "ArrowDown",
        "ArrowLeft",
        "ArrowRight",
        "Home",
        "End",
        "PageUp",
        "PageDown",
        "Tab",
        "Enter",
        "Backspace",
        "Delete",
        "Space"
      ] ->
        {:ok, key}

      true ->
        {:error, :invalid_combo}
    end
  end

  @spec reserved?(String.t()) :: boolean()
  def reserved?(combo) when is_binary(combo) do
    case normalize_combo(combo) do
      {:ok, canonical} -> MapSet.member?(@reserved_shortcuts, canonical)
      _ -> MapSet.member?(@reserved_shortcuts, String.trim(combo))
    end
  end

  def reserved?(_), do: false

  @spec validate_override(String.t(), String.t()) :: :ok | {:error, atom()}
  def validate_override(combo, action_id) when is_binary(combo) and is_binary(action_id) do
    with {:ok, canonical} <- normalize_combo(combo) do
      cond do
        MapSet.member?(@reserved_shortcuts, canonical) ->
          {:error, :browser_reserved}

        canonical == @default_prefix ->
          {:error, :prefix_reserved}

        action_id != "palette.toggle" and Registry.fetch(action_id) == :error ->
          {:error, :unknown_action}

        true ->
          :ok
      end
    end
  end

  def validate_override(_, _), do: {:error, :invalid_override}

  @spec detect_conflicts([map()]) :: [%{key: term(), actions: [String.t()]}]
  def detect_conflicts(bindings) when is_list(bindings) do
    bindings
    |> Enum.group_by(fn b -> {b.prefix, b.combo} end)
    |> Enum.filter(fn {_k, list} -> length(list) > 1 end)
    |> Enum.map(fn {key, list} -> %{key: key, actions: Enum.map(list, & &1.action_id)} end)
  end

  @spec export_json([map()]) :: String.t()
  def export_json(bindings) when is_list(bindings) do
    Jason.encode!(%{
      "version" => 1,
      "prefix" => "Ctrl+Shift+X",
      "bindings" =>
        Enum.map(bindings, fn b ->
          %{
            "combo" => b.combo,
            "action_id" => b.action_id,
            "context" => Atom.to_string(b.context),
            "prefix" => b.prefix
          }
        end)
    })
  end

  @spec import_json(String.t()) :: {:ok, [map()]} | {:error, atom()}
  def import_json(json) when is_binary(json) and byte_size(json) <= @max_import_bytes do
    case Jason.decode(json) do
      {:ok, %{"version" => 1, "bindings" => list}} when is_list(list) and length(list) <= 100 ->
        Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
          prefix =
            case Map.get(item, "prefix") do
              p when is_binary(p) and byte_size(p) <= 32 -> p
              _ -> nil
            end

          with %{"combo" => combo, "action_id" => action_id} <- item,
               :ok <- validate_imported_binding(combo, action_id, prefix),
               {:ok, ctx} <- parse_context(Map.get(item, "context", "workspace")) do
            {:cont,
             {:ok, [%{combo: combo, action_id: action_id, context: ctx, prefix: prefix} | acc]}}
          else
            {:error, reason} -> {:halt, {:error, reason}}
            _ -> {:halt, {:error, :invalid_binding}}
          end
        end)
        |> case do
          {:ok, bindings} -> {:ok, Enum.reverse(bindings)}
          err -> err
        end

      {:ok, _} ->
        {:error, :invalid_schema}

      {:error, _} ->
        {:error, :invalid_json}
    end
  end

  def import_json(json) when is_binary(json), do: {:error, :payload_too_large}
  def import_json(_), do: {:error, :invalid_json}

  defp validate_imported_binding(combo, action_id, nil), do: validate_override(combo, action_id)

  defp validate_imported_binding(combo, action_id, prefix)
       when is_binary(combo) and is_binary(action_id) and is_binary(prefix) do
    trimmed = String.trim(combo)

    cond do
      trimmed == "" or byte_size(trimmed) > 32 or not String.valid?(trimmed) or
          Regex.match?(~r/[\x00-\x1F\x7F]/, trimmed) ->
        {:error, :invalid_combo}

      action_id != "palette.toggle" and Registry.fetch(action_id) == :error ->
        {:error, :unknown_action}

      true ->
        :ok
    end
  end

  defp validate_imported_binding(_, _, _), do: {:error, :invalid_override}

  @doc """
  Produces a read-only preview of effective Rex server bindings returned by
  `RexEx.Clients.keymap/1`. Never executes scripts or remaps unknown actions
  to destructive operations.
  """
  @spec preview_rex_keymap(map() | nil) :: [map()]
  def preview_rex_keymap(%{"bindings" => bindings}) when is_list(bindings) do
    Enum.map(bindings, fn binding ->
      raw_action =
        Map.get(binding, "action") || Map.get(binding, "command") || "unknown"

      keys =
        Map.get(binding, "keys") || Map.get(binding, "key") || ""

      case Map.get(@rex_action_map, raw_action) do
        {web_action, status} ->
          %{
            keys: format_keys(keys),
            rex_action: to_string(raw_action),
            web_action: web_action,
            status: status,
            note: if(status == :partial, do: "Web-specific equivalent", else: "Verified mapping")
          }

        nil ->
          %{
            keys: format_keys(keys),
            rex_action: to_string(raw_action),
            web_action: nil,
            status: :unsupported_native,
            note: "Native-only or unverified in browser; preserved read-only"
          }
      end
    end)
  end

  def preview_rex_keymap(_), do: []

  defp parse_context("global"), do: {:ok, :global}
  defp parse_context("workspace"), do: {:ok, :workspace}
  defp parse_context("terminal"), do: {:ok, :terminal}
  defp parse_context("palette"), do: {:ok, :palette}
  defp parse_context("copy"), do: {:ok, :copy}
  defp parse_context(_), do: {:error, :invalid_context}

  defp format_keys(list) when is_list(list), do: Enum.map_join(list, " ", &to_string/1)
  defp format_keys(other), do: to_string(other)
end
