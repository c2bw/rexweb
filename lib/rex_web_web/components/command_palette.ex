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
  attr :selected_id, :string, default: nil
  attr :pending_confirm, :map, default: nil
  attr :pending_input, :map, default: nil

  def command_palette(assigns) do
    selected_entry =
      if assigns.selected_id do
        Enum.find(assigns.entries, &(&1.id == assigns.selected_id and &1.available?))
      end

    active_descendant = if selected_entry, do: "palette-opt-#{selected_entry.id}"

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
      class="rex-backdrop fixed inset-0 z-50 backdrop-blur-sm flex items-start justify-center pt-[12vh] px-4"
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
        class="rex-panel w-full max-w-md rounded-2xl border border-[var(--rex-danger-border)] overflow-hidden text-xs"
      >
        <div class="rex-panel-header px-5 py-3.5 border-b flex items-center justify-between">
          <h2 id="action-confirm-title" class="rex-confirm-title font-semibold">
            Confirm: {@pending_confirm.action.title}
          </h2>
          <button
            type="button"
            phx-click="cancel_confirm"
            aria-label="Cancel confirmation"
            class="rex-quiet-control inline-flex size-6 items-center justify-center rounded-md cursor-pointer"
          >
            <.ui_icon name={:close} class="size-3.5" />
          </button>
        </div>
        <div id="action-confirm-desc" class="px-5 py-4 rex-text-secondary leading-relaxed">
          {@pending_confirm.action.confirm_message || "Are you sure you want to continue?"}
        </div>
        <div class="rex-panel-footer px-5 py-3 border-t flex items-center justify-end gap-2">
          <button
            type="button"
            phx-click="cancel_confirm"
            data-testid="confirm-cancel-btn"
            data-overlay-focus
            class="rex-control rounded-lg px-3 py-1.5 cursor-pointer"
          >
            Cancel
          </button>
          <button
            type="button"
            phx-click="confirm_pending_action"
            data-testid="confirm-accept-btn"
            class="rex-btn-danger-solid rounded-lg px-3.5 py-1.5 cursor-pointer focus:outline-none focus:ring-2 focus:ring-rose-400"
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
        class="rex-panel w-full max-w-xl rounded-2xl border overflow-hidden text-xs"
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
          <.form
            for={%{}}
            id="palette-param-form"
            phx-submit="submit_palette_input"
            class="flex items-center gap-2"
          >
            <input
              id="palette-param-input"
              data-overlay-focus
              type="text"
              name={@pending_input.action.input_prompt.field}
              placeholder={@pending_input.action.input_prompt.placeholder}
              aria-label={@pending_input.action.title}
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
          </.form>
        </div>

        <div :if={is_nil(@pending_input)}>
          <div class="rex-panel-header border-b px-4 py-3 flex items-center gap-2.5">
            <.ui_icon name={:command} class="size-4 rex-text-muted shrink-0" />
            <.form
              for={%{}}
              id="command-palette-search-form"
              phx-change="palette_search"
              phx-submit="palette_submit"
              class="flex-1"
            >
              <input
                id="command-palette-input"
                data-overlay-focus
                type="text"
                name="query"
                value={@query}
                placeholder="Type a command…"
                aria-label="Search commands"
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
            </.form>
            <kbd class="rex-kbd rounded px-1.5 py-0.5 text-[10px]">
              Esc
            </kbd>
          </div>

          <div
            id="command-palette-list"
            data-preserve-scroll
            role="listbox"
            aria-label="Available commands"
            class="max-h-80 overflow-y-auto py-1.5"
          >
            <div :if={@entries == []} class="px-4 py-6 text-center rex-text-muted">
              No matching commands.
            </div>

            <div
              :for={{section_label, section_entries, section_idx} <- @grouped_entries}
              role="group"
              aria-labelledby={"palette-group-#{section_idx}"}
              class="mb-1"
            >
              <div
                id={"palette-group-#{section_idx}"}
                class="px-3 py-1 text-[10px] font-semibold uppercase tracking-wider rex-text-muted"
              >
                {section_label}
              </div>

              <button
                :for={entry <- section_entries}
                id={"palette-opt-#{entry.id}"}
                type="button"
                role="option"
                aria-selected={to_string(entry.id == @selected_id)}
                aria-disabled={to_string(not entry.available?)}
                disabled={not entry.available?}
                phx-click="palette_select"
                phx-value-action_id={entry.id}
                data-testid={"palette-item-#{entry.id}"}
                data-selected={to_string(entry.id == @selected_id)}
                class={[
                  "w-full text-left px-3 py-2 flex items-center justify-between gap-3 transition-colors border-l-2",
                  if(!entry.available?, do: "opacity-50 cursor-not-allowed rex-text-muted"),
                  if(entry.id == @selected_id,
                    do: "rex-session-selected border-[var(--rex-mint)]",
                    else: "border-transparent enabled:hover:bg-[var(--rex-elevated)]"
                  )
                ]}
              >
                <div class="min-w-0">
                  <div class="flex items-center gap-2">
                    <span class="font-medium truncate">{entry.title}</span>
                    <span
                      :if={entry.destructive}
                      class="rex-badge-danger rounded-md px-1.5 py-0.25 text-[10px]"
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

          <div class="rex-panel-footer border-t px-4 py-2 flex items-center justify-between text-[10px] rex-text-muted">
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

    groups =
      if trimmed == "" do
        {recents, rest} = Enum.split_with(entries, & &1.recent?)

        recent_group =
          if recents == [], do: [], else: [{"Recent", recents}]

        other_groups =
          rest
          |> Enum.chunk_by(& &1.group_label)
          |> Enum.map(fn [first | _] = chunk -> {first.group_label, chunk} end)

        recent_group ++ other_groups
      else
        if entries == [], do: [], else: [{"Matching Commands", entries}]
      end

    groups
    |> Enum.with_index()
    |> Enum.map(fn {{label, items}, idx} -> {label, items, idx} end)
  end
end
