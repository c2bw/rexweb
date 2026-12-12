defmodule RexWebWeb.CommandPalette do
  @moduledoc """
  Accessible fuzzy-searchable command palette, inline argument prompt, and
  destructive-action confirmation dialog for RexWeb (M8).
  """

  use Phoenix.Component
  import RexWebWeb.Icons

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
      class="rex-backdrop fixed inset-0 z-50 backdrop-blur-[2px] flex items-start justify-center pt-[12vh] px-4"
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
        class="rex-panel w-full max-w-md rounded-xl border border-rose-700/70 overflow-hidden text-xs"
      >
        <div class="rex-panel-header px-4 py-3 border-b flex items-center justify-between">
          <h2 id="action-confirm-title" class="rex-confirm-title font-semibold">
            Confirm: {@pending_confirm.action.title}
          </h2>
          <button
            type="button"
            phx-click="cancel_confirm"
            aria-label="Cancel confirmation"
            class="rex-quiet-control inline-flex size-6 items-center justify-center rounded"
          >
            <.ui_icon name={:close} class="size-3.5" />
          </button>
        </div>
        <div id="action-confirm-desc" class="px-4 py-4 rex-text-secondary">
          {@pending_confirm.action.confirm_message || "Are you sure you want to continue?"}
        </div>
        <div class="rex-panel-footer px-4 py-3 border-t flex items-center justify-end gap-2">
          <button
            type="button"
            phx-click="cancel_confirm"
            data-testid="confirm-cancel-btn"
            data-overlay-focus
            class="rex-control rounded-md px-3 py-1.5"
          >
            Cancel
          </button>
          <button
            type="button"
            phx-click="confirm_pending_action"
            data-testid="confirm-accept-btn"
            class="rounded-md bg-rose-600 px-3 py-1.5 font-medium text-white hover:bg-rose-500 focus:outline-none focus:ring-2 focus:ring-rose-400"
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
        class="rex-panel w-full max-w-xl rounded-xl border overflow-hidden text-xs"
      >
        <div :if={@pending_input} class="p-4 space-y-3" data-testid="palette-input-prompt">
          <div class="flex items-center justify-between">
            <span class="font-semibold">{@pending_input.action.title}</span>
            <button
              type="button"
              phx-click="cancel_palette_input"
              class="rex-quiet-control rounded px-1.5 py-0.5"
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
              class="rex-input flex-1 rounded-md px-2.5 py-1.5 text-xs"
            />
            <button
              type="submit"
              data-testid="palette-param-submit"
              class="rex-primary rounded-md px-3 py-1.5"
            >
              {@pending_input.action.input_prompt.submit}
            </button>
          </form>
        </div>

        <div :if={is_nil(@pending_input)}>
          <div class="rex-panel-header border-b px-3 py-2.5 flex items-center gap-2">
            <.ui_icon name={:command} class="size-4 rex-text-muted shrink-0" />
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
                class="w-full bg-transparent text-sm focus:outline-none"
              />
            </form>
            <kbd class="rex-kbd rounded px-1.5 py-0.5 text-[10px]">
              Esc
            </kbd>
          </div>

          <div
            id="command-palette-list"
            role="listbox"
            aria-label="Available commands"
            class="max-h-80 overflow-y-auto py-1.5"
          >
            <div :if={@entries == []} class="px-4 py-6 text-center rex-text-muted">
              No matching commands.
            </div>

            <div :for={{section_label, section_entries} <- @grouped_entries} class="mb-1">
              <div class="px-3 py-1 text-[10px] font-semibold uppercase tracking-wider rex-text-muted">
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
                  "w-full text-left px-3 py-2 flex items-center justify-between gap-3 transition-colors border-l-2",
                  cond do
                    not entry.available? ->
                      "opacity-50 cursor-not-allowed rex-text-muted border-transparent"

                    idx == @selected_index ->
                      "rex-session-selected border-[var(--rex-mint)]"

                    true ->
                      "border-transparent hover:bg-[var(--rex-elevated)]"
                  end
                ]}
              >
                <div class="min-w-0">
                  <div class="flex items-center gap-2">
                    <span class="font-medium truncate">{entry.title}</span>
                    <span
                      :if={entry.destructive}
                      class="rounded bg-rose-950/80 border border-rose-800/60 px-1 text-[10px] text-rose-300"
                    >
                      Confirm
                    </span>
                  </div>
                  <div class="text-[11px] rex-text-muted truncate">
                    {if entry.available?,
                      do: entry.description,
                      else: "Unavailable: #{entry.unavailable_reason}"}
                  </div>
                </div>
                <kbd
                  :if={entry.shortcut}
                  class="rex-kbd shrink-0 rounded px-1.5 py-0.5 text-[10px] font-mono"
                >
                  {entry.shortcut}
                </kbd>
              </button>
            </div>
          </div>

          <div class="rex-panel-footer border-t px-3 py-1.5 flex items-center justify-between text-[10px] rex-text-muted">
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
