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

  @spec defaults() :: [map()]
  def defaults, do: @default_bindings

  @spec reserved?(String.t()) :: boolean()
  def reserved?(combo) when is_binary(combo), do: MapSet.member?(@reserved_shortcuts, combo)
  def reserved?(_), do: false

  @spec validate_override(String.t(), String.t()) :: :ok | {:error, atom()}
  def validate_override(combo, action_id) when is_binary(combo) and is_binary(action_id) do
    trimmed = String.trim(combo)

    cond do
      trimmed == "" or byte_size(trimmed) > 32 ->
        {:error, :invalid_combo}

      reserved?(trimmed) ->
        {:error, :browser_reserved}

      action_id != "palette.toggle" and Registry.fetch(action_id) == :error ->
        {:error, :unknown_action}

      true ->
        :ok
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
          with %{"combo" => combo, "action_id" => action_id} <- item,
               :ok <- validate_override(combo, action_id),
               {:ok, ctx} <- parse_context(Map.get(item, "context", "workspace")) do
            prefix =
              case Map.get(item, "prefix") do
                p when is_binary(p) and byte_size(p) <= 32 -> p
                nil -> nil
                _ -> nil
              end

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
