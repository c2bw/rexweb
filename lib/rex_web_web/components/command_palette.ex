defmodule RexWebWeb.CommandPalette do
  @moduledoc """
  Accessible fuzzy-searchable command palette, inline argument prompt, and
  destructive-action confirmation dialog for RexWeb (M8).
  """

  use Phoenix.Component

  attr :open, :boolean, required: true
  attr :query, :string, default: ""
  attr :entries, :list, default: []
  attr :selected_index, :integer, default: 0
  attr :pending_confirm, :map, default: nil
  attr :pending_input, :map, default: nil

  def command_palette(assigns) do
    selected_entry = Enum.at(assigns.entries, assigns.selected_index)
    active_descendant = if selected_entry, do: "palette-opt-#{selected_entry.id}", else: nil

    assigns =
      assigns
      |> assign(:active_descendant, active_descendant)
      |> assign(:grouped_entries, group_entries(assigns.entries, assigns.query))

    ~H"""
    <div
      :if={@open || @pending_confirm}
      id="command-palette-backdrop"
      phx-hook="CommandPaletteHook"
      data-open={to_string(@open || not is_nil(@pending_confirm))}
      class="fixed inset-0 z-50 bg-black/60 backdrop-blur-[1px] flex items-start justify-center pt-[12vh] px-4"
    >
      <div
        :if={@pending_confirm}
        id="action-confirm-dialog"
        tabindex="-1"
        data-dismiss-event="palette_close"
        role="alertdialog"
        aria-modal="true"
        aria-labelledby="action-confirm-title"
        aria-describedby="action-confirm-desc"
        data-testid="action-confirm-dialog"
        class="w-full max-w-md rounded-lg border border-red-800/70 bg-zinc-900 shadow-2xl overflow-hidden text-xs"
      >
        <div class="px-4 py-3 border-b border-zinc-800 flex items-center justify-between">
          <h2 id="action-confirm-title" class="font-semibold text-red-200">
            Confirm: {@pending_confirm.action.title}
          </h2>
          <button
            type="button"
            phx-click="cancel_confirm"
            aria-label="Cancel confirmation"
            class="text-zinc-400 hover:text-white px-1"
          >
            ×
          </button>
        </div>
        <div id="action-confirm-desc" class="px-4 py-4 text-zinc-300">
          {@pending_confirm.action.confirm_message || "Are you sure you want to continue?"}
        </div>
        <div class="px-4 py-3 bg-zinc-950/60 border-t border-zinc-800 flex items-center justify-end gap-2">
          <button
            type="button"
            phx-click="cancel_confirm"
            data-testid="confirm-cancel-btn"
            data-overlay-focus
            class="rounded border border-zinc-700 bg-zinc-800 px-3 py-1.5 text-zinc-200 hover:bg-zinc-700 focus:outline-none focus:ring-2 focus:ring-emerald-500"
          >
            Cancel
          </button>
          <button
            type="button"
            phx-click="confirm_pending_action"
            data-testid="confirm-accept-btn"
            class="rounded bg-red-600 px-3 py-1.5 font-medium text-white hover:bg-red-500 focus:outline-none focus:ring-2 focus:ring-red-400"
          >
            Confirm
          </button>
        </div>
      </div>

      <div
        :if={@open && is_nil(@pending_confirm)}
        id="command-palette-dialog"
        tabindex="-1"
        data-dismiss-event="palette_close"
        role="dialog"
        aria-modal="true"
        aria-label="Command Palette"
        data-testid="command-palette"
        class="w-full max-w-xl rounded-lg border border-zinc-700 bg-zinc-900 shadow-2xl overflow-hidden text-xs"
      >
        <div :if={@pending_input} class="p-4 space-y-3" data-testid="palette-input-prompt">
          <div class="flex items-center justify-between">
            <span class="font-semibold text-zinc-100">{@pending_input.action.title}</span>
            <button
              type="button"
              phx-click="cancel_palette_input"
              class="text-zinc-400 hover:text-white"
            >
              Back (Esc)
            </button>
          </div>
          <form phx-submit="submit_palette_input" class="flex items-center gap-2">
            <input
              id="palette-param-input"
              data-overlay-focus
              type="text"
              name={@pending_input.action.input_prompt.field}
              placeholder={@pending_input.action.input_prompt.placeholder}
              autofocus
              autocomplete="off"
              data-testid="palette-param-input"
              data-overlay-focus
              class="flex-1 rounded border border-zinc-600 bg-zinc-950 px-2.5 py-1.5 text-xs text-zinc-100 focus:border-emerald-500 focus:outline-none"
            />
            <button
              type="submit"
              data-testid="palette-param-submit"
              class="rounded bg-emerald-600 px-3 py-1.5 font-medium text-white hover:bg-emerald-500"
            >
              {@pending_input.action.input_prompt.submit}
            </button>
          </form>
        </div>

        <div :if={is_nil(@pending_input)}>
          <div class="border-b border-zinc-800 px-3 py-2.5 flex items-center gap-2">
            <span class="text-zinc-500 select-none" aria-hidden="true">⌘</span>
            <form phx-change="palette_search" phx-submit="palette_submit" class="flex-1">
              <input
                id="command-palette-input"
                data-overlay-focus
                type="text"
                name="query"
                value={@query}
                placeholder="Type a command…"
                autocomplete="off"
                autofocus
                role="combobox"
                aria-expanded="true"
                aria-autocomplete="list"
                aria-controls="command-palette-list"
                aria-activedescendant={@active_descendant}
                data-testid="command-palette-input"
                data-overlay-focus
                class="w-full bg-transparent text-sm text-zinc-100 placeholder-zinc-500 focus:outline-none"
              />
            </form>
            <kbd class="rounded border border-zinc-700 bg-zinc-800 px-1.5 py-0.5 text-[10px] text-zinc-400">
              Esc
            </kbd>
          </div>

          <div
            id="command-palette-list"
            role="listbox"
            aria-label="Available commands"
            class="max-h-80 overflow-y-auto py-1.5"
          >
            <div :if={@entries == []} class="px-4 py-6 text-center text-zinc-500">
              No matching commands.
            </div>

            <div :for={{section_label, section_entries} <- @grouped_entries} class="mb-1">
              <div class="px-3 py-1 text-[10px] font-semibold uppercase tracking-wider text-zinc-500">
                {section_label}
              </div>

              <button
                :for={{entry, idx} <- section_entries}
                id={"palette-opt-#{entry.id}"}
                type="button"
                role="option"
                aria-selected={to_string(idx == @selected_index)}
                aria-disabled={to_string(not entry.available?)}
                disabled={not entry.available?}
                phx-click="palette_select"
                phx-value-action_id={entry.id}
                data-testid={"palette-item-#{entry.id}"}
                data-selected={to_string(idx == @selected_index)}
                class={[
                  "w-full text-left px-3 py-2 flex items-center justify-between gap-3 transition-colors",
                  cond do
                    not entry.available? ->
                      "opacity-50 cursor-not-allowed text-zinc-500"

                    idx == @selected_index ->
                      "bg-emerald-600/20 text-zinc-100 border-l-2 border-emerald-400"

                    true ->
                      "text-zinc-200 hover:bg-zinc-800/80 border-l-2 border-transparent"
                  end
                ]}
              >
                <div class="min-w-0">
                  <div class="flex items-center gap-2">
                    <span class="font-medium truncate">{entry.title}</span>
                    <span
                      :if={entry.destructive}
                      class="rounded bg-red-950/80 border border-red-800/60 px-1 text-[10px] text-red-300"
                    >
                      Confirm
                    </span>
                  </div>
                  <div class="text-[11px] text-zinc-400 truncate">
                    {if entry.available?,
                      do: entry.description,
                      else: "Unavailable: #{entry.unavailable_reason}"}
                  </div>
                </div>
                <kbd
                  :if={entry.shortcut}
                  class="shrink-0 rounded border border-zinc-700 bg-zinc-800 px-1.5 py-0.5 text-[10px] font-mono text-zinc-300"
                >
                  {entry.shortcut}
                </kbd>
              </button>
            </div>
          </div>

          <div class="border-t border-zinc-800 bg-zinc-950/60 px-3 py-1.5 flex items-center justify-between text-[10px] text-zinc-500">
            <span>↑↓ navigate · ↵ run · Esc close</span>
            <span>{length(@entries)} command(s)</span>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp group_entries(entries, query) do
    trimmed = String.trim(query || "")
    indexed = Enum.with_index(entries)

    if trimmed == "" do
      {recents, rest} = Enum.split_with(indexed, fn {entry, _idx} -> entry.recent? end)

      recent_group =
        if recents == [], do: [], else: [{"Recent", recents}]

      other_groups =
        rest
        |> Enum.chunk_by(fn {entry, _idx} -> entry.group_label end)
        |> Enum.map(fn [{first, _} | _] = chunk -> {first.group_label, chunk} end)

      recent_group ++ other_groups
    else
      if indexed == [], do: [], else: [{"Matching Commands", indexed}]
    end
  end
end
