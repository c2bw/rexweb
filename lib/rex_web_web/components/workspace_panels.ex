defmodule RexWebWeb.WorkspacePanels do
  @moduledoc """
  Functional UI panels and modals for Appearance Settings, Global Activity &
  Host Switcher, File Downloads, Loopback Port Forwards, and Responsive Mobile
  Modifier Toolbar.
  """

  use Phoenix.Component

  import RexWebWeb.Icons
  import RexWebWeb.TokenUsageFields

  alias RexWeb.Actions.Keymap
  alias RexWeb.{CustomScripts, Preferences}

  attr :open, :boolean, required: true
  attr :keymap_error, :string, default: nil
  attr :keymap_notice, :string, default: nil
  attr :keymap_overrides, :map, default: %{}
  attr :action_ids, :list, default: []

  def keymap_modal(assigns) do
    ~H"""
    <div
      :if={@open}
      id="workspace-keymap-dialog"
      tabindex="-1"
      data-dismiss-event="close_keymap"
      role="dialog"
      aria-modal="true"
      aria-label="Keyboard Shortcuts"
      data-testid="keymap-dialog"
      class="rex-backdrop fixed inset-0 z-50 backdrop-blur-sm flex items-center justify-center p-4"
    >
      <div class="rex-panel w-full max-w-2xl max-h-[80vh] rounded-2xl border flex flex-col overflow-hidden text-xs">
        <div class="rex-panel-header px-5 py-3.5 border-b flex items-center justify-between">
          <div>
            <h2 class="text-sm font-semibold">Keyboard Shortcuts &amp; Modes</h2>
            <p class="text-[11px] rex-text-muted">
              Browser-safe defaults. Prefix sequence:
              <kbd class="rex-kbd rounded px-1 py-0.5 font-mono text-[10px]">Ctrl+Shift+X</kbd>
              (2s timeout, Esc cancels).
            </p>
          </div>
          <button
            type="button"
            phx-click="close_keymap"
            data-overlay-focus
            class="rex-control min-h-7 rounded-lg px-2.5 cursor-pointer"
          >
            Close
          </button>
        </div>
        <div class="rex-panel-footer px-5 py-3 border-b space-y-2">
          <div
            :if={@keymap_error}
            role="alert"
            class="rex-alert-error rounded-lg px-2.5 py-1.5"
          >
            {@keymap_error}
          </div>
          <div
            :if={@keymap_notice}
            role="status"
            class="rex-alert-notice rounded-lg px-2.5 py-1.5"
          >
            {@keymap_notice}
          </div>
          <.form
            for={%{}}
            id="keymap-override-form"
            phx-submit="save_keymap_override"
            class="flex flex-wrap items-center gap-2"
          >
            <select
              name="action_id"
              id="keymap-action-select"
              aria-label="Action"
              data-preserve-choice
              data-testid="keymap-action-select"
              class="rex-input flex-1 min-w-[160px] rounded-md px-2 py-1 font-mono"
            >
              <option :for={aid <- @action_ids} value={aid}>
                {aid}
              </option>
            </select>
            <input
              id="keymap-combo-input"
              type="text"
              name="combo"
              aria-label="Shortcut key combination"
              placeholder="e.g. Alt+Shift+U"
              required
              data-testid="keymap-combo-input"
              class="rex-input w-40 rounded-md px-2 py-1 font-mono"
            />
            <button
              type="submit"
              data-testid="keymap-save-btn"
              class="rex-primary rounded-md px-2.5 py-1"
            >
              Bind
            </button>
            <button
              type="button"
              phx-click="reset_keymap_overrides"
              data-testid="keymap-reset-btn"
              class="rex-control rounded-md px-2.5 py-1"
            >
              Reset
            </button>
          </.form>
        </div>
        <div id="keymap-bindings" data-preserve-scroll class="flex-1 overflow-y-auto p-4 space-y-2">
          <div
            :for={b <- Keymap.defaults()}
            class="flex items-center justify-between border-b rex-border pb-1.5"
          >
            <span class="font-mono">{b.action_id}</span>
            <span class="flex items-center gap-2">
              <span
                :if={is_nil(b.prefix) && Map.has_key?(@keymap_overrides, b.action_id)}
                class="rex-badge-accent rounded px-1.5 py-0.5 text-[10px] font-mono"
              >
                {@keymap_overrides[b.action_id]}
              </span>
              <span class="text-[10px] uppercase rex-text-muted">{b.context}</span>
              <kbd class="rex-kbd rounded px-1.5 py-0.5 font-mono text-[11px]">
                {if b.prefix, do: "#{b.prefix} → #{b.combo}", else: b.combo}
              </kbd>
            </span>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr :open, :boolean, required: true
  attr :scripts, :any, required: true
  attr :harnesses, :list, required: true
  attr :harnesses_list, :any, required: true
  attr :mode, :atom, required: true
  attr :selection, :map, required: true
  attr :form, :any, required: true
  attr :error, :string, required: true
  attr :sessions, :list, required: true
  attr :host, :any, required: true
  attr :ready, :boolean, required: true

  def custom_scripts_modal(assigns) do
    ~H"""
    <div
      :if={@open}
      id="custom-scripts-modal"
      tabindex="-1"
      data-dismiss-event="close_panel"
      role="dialog"
      aria-modal="true"
      aria-labelledby="custom-scripts-heading"
      class="rex-backdrop fixed inset-0 z-50 flex items-center justify-center p-4 backdrop-blur-sm"
    >
      <div
        id="custom-scripts-scroll"
        data-preserve-scroll
        class="rex-panel w-full max-w-xl max-h-[90dvh] overflow-y-auto rounded-2xl border text-xs"
      >
        <div class="rex-panel-header flex items-center justify-between gap-3 border-b px-5 py-3.5">
          <div>
            <h2 id="custom-scripts-heading" class="text-sm font-semibold">Custom scripts</h2>
            <p class="text-[11px] rex-text-muted">
              Reusable prompts and coding harnesses for launching sessions.
            </p>
          </div>
          <button
            type="button"
            phx-click="close_panel"
            data-overlay-focus
            class="rex-control min-h-7 rounded-lg px-2.5 cursor-pointer"
          >
            Close
          </button>
        </div>

        <div class="space-y-5 p-5">
          <p :if={@error} role="alert" class="rex-alert-error rounded-lg px-3 py-2 text-[11px]">
            {@error}
          </p>

          <div :if={is_nil(@mode)} class="space-y-5">
            <section class="space-y-2.5">
              <div class="flex items-center justify-between gap-2">
                <h3 class="text-[11px] font-semibold uppercase tracking-wider rex-text-muted">
                  Saved scripts
                </h3>
                <button
                  type="button"
                  phx-click="new_custom_script"
                  class="rex-primary min-h-7 rounded-lg px-2.5 cursor-pointer"
                >
                  New script
                </button>
              </div>
              <ul id="custom-scripts-list" phx-update="stream" class="space-y-2">
                <li
                  id="custom-scripts-empty"
                  class="hidden only:block rex-card rounded-xl px-4 py-6 text-center rex-text-muted"
                >
                  Save a prompt to reuse as the first message in a coding harness.
                </li>
                <li
                  :for={{dom_id, script} <- @scripts}
                  id={dom_id}
                  class="rex-card rounded-xl px-3 py-2.5 flex items-center justify-between gap-2.5"
                >
                  <span class="min-w-0 flex-1 font-medium rex-text-secondary wrap-anywhere">
                    {script["title"]}
                  </span>
                  <div class="flex shrink-0 items-center gap-1.5">
                    <button
                      type="button"
                      phx-click="select_custom_script"
                      phx-value-id={script["id"]}
                      phx-value-mode="edit"
                      aria-label={"Edit #{script["title"]}"}
                      class="rex-quiet-control min-h-7 rounded-md px-2.5 cursor-pointer"
                    >
                      Edit
                    </button>
                    <button
                      type="button"
                      phx-click="select_custom_script"
                      phx-value-id={script["id"]}
                      phx-value-mode="run"
                      aria-label={"Run #{script["title"]}"}
                      class="rex-control min-h-7 rounded-md px-2.5 font-medium cursor-pointer"
                    >
                      Run
                    </button>
                  </div>
                </li>
              </ul>
            </section>

            <section
              aria-labelledby="script-harnesses-heading"
              class="space-y-2.5 border-t rex-border pt-4"
            >
              <div class="flex items-center justify-between gap-2">
                <h3
                  id="script-harnesses-heading"
                  class="text-[11px] font-semibold uppercase tracking-wider rex-text-muted"
                >
                  Coding harnesses
                </h3>
                <button
                  type="button"
                  phx-click="edit_script_harness"
                  class="rex-control min-h-7 rounded-lg px-2.5 cursor-pointer"
                >
                  Add harness
                </button>
              </div>
              <ul id="script-harnesses-list" phx-update="stream" class="space-y-2">
                <li
                  id="script-harnesses-empty"
                  class="hidden only:block rex-card rounded-xl px-4 py-6 text-center rex-text-muted"
                >
                  Add a coding harness to run your scripts.
                </li>
                <li
                  :for={{dom_id, harness} <- @harnesses_list}
                  id={dom_id}
                  class="rex-card rounded-xl px-3 py-2.5 flex items-center justify-between gap-2.5"
                >
                  <div class="min-w-0 flex-1 space-y-0.5 wrap-anywhere">
                    <p class="font-medium rex-text-secondary">{harness["name"]}</p>
                    <code class="rex-text-muted font-mono text-[11px]">{harness["command"]}</code>
                  </div>
                  <button
                    type="button"
                    phx-click="edit_script_harness"
                    phx-value-id={harness["id"]}
                    aria-label={"Edit harness #{harness["name"]}"}
                    class="rex-quiet-control shrink-0 min-h-7 rounded-md px-2.5 cursor-pointer"
                  >
                    Edit
                  </button>
                </li>
              </ul>
            </section>
          </div>

          <.form
            :if={@mode == :harness}
            for={@form}
            id="script-harness-editor"
            phx-submit="save_script_harness"
            class="space-y-3.5"
          >
            <h3 class="text-xs font-semibold uppercase tracking-wider rex-text-muted">
              {if @selection, do: "Edit harness", else: "Add harness"}
            </h3>
            <div class="grid gap-3 sm:grid-cols-2">
              <div class="min-w-0 space-y-1">
                <label for={@form[:name].id} class="block text-[11px] font-medium rex-text-secondary">
                  Name
                </label>
                <input
                  id={@form[:name].id}
                  name={@form[:name].name}
                  value={@form[:name].value}
                  type="text"
                  required
                  maxlength={CustomScripts.max_title()}
                  class="rex-input w-full rounded-lg px-2.5 py-1.5"
                />
              </div>
              <div class="min-w-0 space-y-1">
                <label
                  for={@form[:command].id}
                  class="block text-[11px] font-medium rex-text-secondary"
                >
                  Command
                </label>
                <input
                  id={@form[:command].id}
                  name={@form[:command].name}
                  value={@form[:command].value}
                  type="text"
                  required
                  maxlength="4096"
                  class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono"
                />
              </div>
            </div>
            <div class="space-y-1">
              <label
                for={@form[:cli_flags].id}
                class="block text-[11px] font-medium rex-text-secondary"
              >
                CLI flags <span class="rex-text-muted font-normal">(optional)</span>
              </label>
              <input
                id={@form[:cli_flags].id}
                name={@form[:cli_flags].name}
                value={@form[:cli_flags].value}
                type="text"
                maxlength={CustomScripts.max_flags()}
                aria-describedby="script-harness-prompt-help"
                class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono"
              />
              <p id="script-harness-prompt-help" class="rex-text-muted text-[11px] leading-relaxed">
                RexWeb appends the first message as a positional argument. Use
                <code class="rex-kbd rounded px-1 py-0.25 font-mono text-[10px]">{"{prompt}"}</code>
                to place it in a flag instead.
              </p>
            </div>
            <div class="flex flex-wrap items-center gap-2 border-t rex-border pt-3.5">
              <button type="submit" class="rex-primary min-h-8 rounded-lg px-3 cursor-pointer">
                Save harness
              </button>
              <button
                type="button"
                phx-click="cancel_custom_script"
                class="rex-control min-h-8 rounded-lg px-3 cursor-pointer"
              >
                Cancel
              </button>
              <button
                :if={@selection}
                type="button"
                phx-click="delete_script_harness"
                data-confirm="Delete this coding harness? Scripts that use it will need a new harness."
                class="rex-btn-danger ml-auto min-h-8 rounded-lg px-3 cursor-pointer"
              >
                Delete harness
              </button>
            </div>
          </.form>

          <.form
            :if={@mode == :edit}
            for={@form}
            id="custom-script-editor"
            phx-submit="save_custom_script"
            class="space-y-3.5"
          >
            <h3 class="text-xs font-semibold uppercase tracking-wider rex-text-muted">
              {if @selection, do: "Edit script", else: "New script"}
            </h3>
            <label class="block space-y-1">
              <span class="block text-[11px] font-medium rex-text-secondary">Name</span>
              <input
                type="text"
                name={@form[:title].name}
                value={@form[:title].value}
                required
                maxlength={CustomScripts.max_title()}
                class="rex-input w-full rounded-lg px-2.5 py-1.5"
              />
            </label>
            <div class="space-y-1">
              <label
                for={@form[:script_prompt].id}
                class="block text-[11px] font-medium rex-text-secondary"
              >
                Prompt
              </label>
              <textarea
                id={@form[:script_prompt].id}
                name={@form[:script_prompt].name}
                required
                rows="7"
                maxlength={CustomScripts.max_prompt()}
                class="rex-input w-full rounded-lg px-2.5 py-2 leading-relaxed"
              >{Phoenix.HTML.Form.normalize_value("textarea", @form[:script_prompt].value)}</textarea>
            </div>
            <.script_harness_field
              field={@form[:harness_id]}
              label="Default coding harness"
              harnesses={@harnesses}
              empty_label="Choose when running"
            />
            <p
              :for={{command, flags} <- List.wrap(CustomScripts.previous_flags(@selection))}
              :if={@form[:harness_id].value == ""}
              class="rex-text-muted text-[11px] wrap-anywhere"
            >
              Previous startup settings
              <code class="rex-kbd rounded px-1.5 py-0.5 font-mono text-[10px]">
                {command} {flags}
              </code>
            </p>
            <div class="flex flex-wrap items-center gap-2 border-t rex-border pt-3.5">
              <button type="submit" class="rex-primary min-h-8 rounded-lg px-3 cursor-pointer">
                Save script
              </button>
              <button
                type="button"
                phx-click="cancel_custom_script"
                class="rex-control min-h-8 rounded-lg px-3 cursor-pointer"
              >
                Cancel
              </button>
              <button
                :if={@selection}
                type="button"
                phx-click="delete_custom_script"
                data-confirm="Delete this saved script?"
                class="rex-btn-danger ml-auto min-h-8 rounded-lg px-3 cursor-pointer"
              >
                Delete script
              </button>
            </div>
          </.form>

          <.form
            :if={@mode == :run}
            for={@form}
            id="custom-script-launch"
            phx-change="change_custom_script_run"
            phx-submit="launch_custom_script"
            class="space-y-3.5"
          >
            <div class="flex items-center justify-between gap-2 flex-wrap">
              <h3 class="text-sm font-semibold wrap-anywhere">{@selection["title"]}</h3>
              <span :if={@host} class="rex-badge rounded-md px-2 py-0.5 text-[10px]">
                Rex host <strong class="font-semibold">{@host.name}</strong>
              </span>
            </div>
            <pre
              id="script-prompt-scroll"
              data-preserve-scroll={@selection["id"]}
              class="rex-card max-h-36 overflow-y-auto rounded-xl px-3 py-2.5 font-sans text-xs leading-relaxed whitespace-pre-wrap wrap-anywhere"
            >{@selection["script_prompt"]}</pre>
            <div class="space-y-2">
              <div
                :for={
                  {{key, text}, index} <-
                    @form[:script_messages].value |> Enum.sort() |> Enum.with_index(1)
                }
                id={"custom-script-message-row-#{key}"}
                class="space-y-1"
              >
                <div class="flex items-center justify-between gap-2">
                  <label
                    for={"custom-script-message-#{key}"}
                    class="block text-[11px] font-medium rex-text-secondary"
                  >
                    {if index == 1, do: "Additional message", else: "Additional message #{index}"}
                  </label>
                  <button
                    :if={map_size(@form[:script_messages].value) > 1}
                    type="button"
                    phx-click="remove_custom_script_message"
                    phx-value-key={key}
                    class="rex-quiet-control rounded px-1.5 py-0.5 text-[10px] cursor-pointer"
                  >
                    Remove
                  </button>
                </div>
                <textarea
                  id={"custom-script-message-#{key}"}
                  name={"#{@form[:script_messages].name}[#{key}]"}
                  rows="3"
                  maxlength={CustomScripts.max_prompt()}
                  class="rex-input w-full rounded-lg px-2.5 py-2 leading-relaxed"
                >{Phoenix.HTML.Form.normalize_value("textarea", text)}</textarea>
              </div>
              <button
                :if={map_size(@form[:script_messages].value) < length(CustomScripts.message_keys())}
                type="button"
                phx-click="append_custom_script_message"
                class="rex-control min-h-7 rounded-lg px-2.5 text-[11px] cursor-pointer"
              >
                Add message
              </button>
            </div>
            <p :if={not @ready} class="rex-alert-warn rounded-lg px-3 py-2 text-[11px]">
              Connect to a Rex host to run this script.
            </p>
            <p class="rex-text-muted text-[11px]">
              The saved prompt and any additional messages are sent together as the first message.
            </p>
            <div class="grid gap-3 sm:grid-cols-2">
              <.script_harness_field
                field={@form[:harness_id]}
                label="Coding harness"
                harnesses={@harnesses}
                empty_label="Select a harness"
              />
              <div class="min-w-0 space-y-1">
                <label
                  for={@form[:destination].id}
                  class="block text-[11px] font-medium rex-text-secondary"
                >
                  Rex session
                </label>
                <select
                  id={@form[:destination].id}
                  name={@form[:destination].name}
                  class="rex-input w-full truncate rounded-lg px-2.5 py-1.5"
                >
                  <option
                    :if={
                      @form[:destination].value != "" and
                        not Enum.any?(@sessions, &(&1.id == @form[:destination].value))
                    }
                    value="unavailable"
                    disabled
                    selected
                  >
                    Select a session
                  </option>
                  <option value="" selected={@form[:destination].value == ""}>
                    Create new session
                  </option>
                  <option
                    :for={session <- @sessions}
                    value={session.id}
                    selected={@form[:destination].value == session.id}
                  >
                    {session.label}
                  </option>
                </select>
              </div>
            </div>
            <%= if harness = Enum.find(@harnesses, &(&1["id"] == @form[:harness_id].value)) do %>
              <div class="rex-card rounded-lg px-2.5 py-1.5 text-[11px] rex-text-muted wrap-anywhere">
                Command
                <code class="ml-1 font-mono rex-text-secondary">
                  {harness["command"]} {harness["cli_flags"]}
                </code>
              </div>
            <% end %>
            <p :if={@harnesses == []} class="rex-alert-warn rounded-lg px-3 py-2 text-[11px]">
              Add a coding harness from Custom scripts to enable launching.
            </p>
            <label class="block space-y-1">
              <span class="block text-[11px] font-medium rex-text-secondary">
                Working directory <span class="rex-text-muted font-normal">(optional)</span>
              </span>
              <input
                type="text"
                name={@form[:cwd].name}
                value={@form[:cwd].value}
                placeholder="/path/on/rex-host"
                maxlength="4096"
                class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono"
              />
            </label>
            <div class="flex flex-wrap items-center gap-2 border-t rex-border pt-3.5">
              <button
                type="submit"
                disabled={
                  not @ready or
                    not Enum.any?(@harnesses, &(&1["id"] == @form[:harness_id].value)) or
                    (@form[:destination].value != "" and
                       not Enum.any?(@sessions, &(&1.id == @form[:destination].value)))
                }
                phx-disable-with="Launching…"
                class="rex-primary min-h-8 rounded-lg px-3.5 cursor-pointer"
              >
                Run script
              </button>
              <button
                type="button"
                phx-click="cancel_custom_script"
                class="rex-control min-h-8 rounded-lg px-3 cursor-pointer"
              >
                Cancel
              </button>
            </div>
          </.form>
        </div>
      </div>
    </div>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :label, :string, required: true
  attr :harnesses, :list, required: true
  attr :empty_label, :string, required: true

  defp script_harness_field(assigns) do
    ~H"""
    <div class="min-w-0 space-y-1">
      <label for={@field.id} class="block text-[11px] font-medium rex-text-secondary">{@label}</label>
      <select id={@field.id} name={@field.name} class="rex-input w-full rounded-lg px-2.5 py-1.5">
        <option value="" selected={not Enum.any?(@harnesses, &(&1["id"] == @field.value))}>
          {@empty_label}
        </option>
        <option
          :for={harness <- @harnesses}
          value={harness["id"]}
          selected={@field.value == harness["id"]}
        >
          {harness["name"]}
        </option>
      </select>
    </div>
    """
  end

  attr :open, :boolean, required: true
  attr :ghostty_import_error, :string, default: nil
  attr :ghostty_import_notice, :string, default: nil

  def appearance_modal(assigns) do
    ~H"""
    <div
      :if={@open}
      id="appearance-settings-modal"
      tabindex="-1"
      data-dismiss-event="close_panel"
      role="dialog"
      aria-modal="true"
      aria-label="Terminal Appearance Settings"
      data-testid="appearance-modal"
      class="rex-backdrop fixed inset-0 z-50 backdrop-blur-sm flex items-center justify-center p-4"
    >
      <div
        id="appearance-scroll"
        data-preserve-scroll
        class="rex-panel w-full max-w-lg max-h-[90dvh] overflow-y-auto rounded-2xl border text-xs"
      >
        <div class="rex-panel-header px-5 py-3.5 border-b flex items-center justify-between gap-3">
          <div>
            <h2 class="text-sm font-semibold">Terminal Appearance</h2>
            <p class="text-[11px] rex-text-muted">
              Saved in this browser. Also updates workspace chrome to match.
            </p>
          </div>
          <button
            type="button"
            phx-click="close_panel"
            data-testid="close-appearance-btn"
            data-overlay-focus
            class="rex-control min-h-7 rounded-lg px-2.5 cursor-pointer"
          >
            Close
          </button>
        </div>

        <div
          id="appearance-controls"
          phx-hook="AppearanceControlsHook"
          phx-update="ignore"
          class="p-4 space-y-4"
        >
          <div class="grid grid-cols-2 gap-3">
            <label class="space-y-1">
              <span class="block text-[11px] rex-text-muted">Curated Theme</span>
              <select
                data-pref-select="theme"
                data-testid="pref-theme-select"
                class="rex-input w-full rounded-md px-2 py-1.5"
              >
                <option value="dark">RexWeb Dark</option>
                <option value="light">RexWeb Light</option>
                <option value="high-contrast">High Contrast</option>
                <option value="nordic">Nordic Slate</option>
                <option value="custom">Imported Custom</option>
              </select>
            </label>

            <label class="space-y-1">
              <span class="block text-[11px] rex-text-muted">Font Family</span>
              <select
                data-pref-select="font_family"
                data-testid="pref-font-select"
                class="rex-input w-full rounded-md px-2 py-1.5"
              >
                <option :for={font <- Preferences.allowed_fonts()} value={font}>{font}</option>
              </select>
            </label>

            <label class="space-y-1">
              <span class="block text-[11px] rex-text-muted">Cursor Style</span>
              <select
                data-pref-select="cursor_style"
                data-testid="pref-cursor-select"
                class="rex-input w-full rounded-md px-2 py-1.5"
              >
                <option value="block">Block</option>
                <option value="bar">Bar</option>
                <option value="underline">Underline</option>
              </select>
            </label>

            <label class="flex items-center gap-2 pt-5 cursor-pointer">
              <input
                type="checkbox"
                data-pref-checkbox="cursor_blink"
                data-testid="pref-cursor-blink"
                class="rounded"
              />
              <span>Cursor blink</span>
            </label>
          </div>

          <div class="pt-3 border-t rex-border space-y-3">
            <div class="flex items-start justify-between gap-2">
              <div>
                <div class="font-medium">Activity Sound Alerts</div>
                <p class="text-[11px] rex-text-muted">
                  Play browser-synthesized cues when a working harness finishes, blocks, or errors.
                </p>
              </div>
              <label class="inline-flex items-center gap-1.5 shrink-0 cursor-pointer pt-0.5">
                <input
                  type="checkbox"
                  data-pref-checkbox="sound_enabled"
                  data-testid="pref-sound-enabled"
                  class="rounded"
                />
                <span class="font-medium">Enabled</span>
              </label>
            </div>

            <div data-sound-options class="space-y-3">
              <div class="grid grid-cols-1 sm:grid-cols-2 gap-2">
                <label class="flex items-center gap-2 cursor-pointer">
                  <input
                    type="checkbox"
                    data-pref-checkbox="sound_on_done"
                    data-testid="pref-sound-on-done"
                    class="rounded"
                  />
                  <span>Working → Done</span>
                </label>

                <label class="flex items-center gap-2 cursor-pointer">
                  <input
                    type="checkbox"
                    data-pref-checkbox="sound_on_attention"
                    data-testid="pref-sound-on-attention"
                    class="rounded"
                  />
                  <span>Working → Blocked / Error</span>
                </label>
              </div>

              <div class="grid grid-cols-2 gap-3">
                <label class="space-y-1">
                  <span class="block text-[11px] rex-text-muted">When to Play</span>
                  <select
                    data-pref-select="sound_scope"
                    data-testid="pref-sound-scope"
                    class="rex-input w-full rounded-md px-2 py-1.5"
                  >
                    <option value="always">Always</option>
                    <option value="unfocused">Only when unfocused</option>
                  </select>
                </label>

                <label class="space-y-1">
                  <span class="block text-[11px] rex-text-muted">Sound Style</span>
                  <select
                    data-pref-select="sound_preset"
                    data-testid="pref-sound-preset"
                    class="rex-input w-full rounded-md px-2 py-1.5"
                  >
                    <option value="chime">Chime</option>
                    <option value="bell">Bell</option>
                    <option value="soft">Soft</option>
                  </select>
                </label>
              </div>

              <div class="flex flex-wrap items-center justify-between gap-2">
                <label class="flex items-center gap-2 flex-1 min-w-[160px]">
                  <span class="text-[11px] rex-text-muted shrink-0">Volume</span>
                  <input
                    type="range"
                    min="0"
                    max="100"
                    step="5"
                    value="60"
                    data-pref-range="sound_volume"
                    data-testid="pref-sound-volume"
                    class="flex-1 accent-current cursor-pointer"
                  />
                  <span
                    data-pref-volume-label
                    class="text-[11px] font-mono w-8 text-right rex-text-muted"
                  >
                    60%
                  </span>
                </label>

                <div class="flex items-center gap-1.5">
                  <button
                    type="button"
                    data-sound-test="done"
                    data-testid="pref-sound-test-done"
                    class="rex-control rounded-md px-2 py-1 text-[11px] cursor-pointer"
                  >
                    Test Done
                  </button>
                  <button
                    type="button"
                    data-sound-test="attention"
                    data-testid="pref-sound-test-attention"
                    class="rex-control rounded-md px-2 py-1 text-[11px] cursor-pointer"
                  >
                    Test Blocked/Error
                  </button>
                </div>
              </div>
            </div>
          </div>

          <div class="flex items-center justify-between pt-2 border-t rex-border">
            <span class="text-[11px] rex-text-muted">Font size: 11–22 px (status bar A-/A+)</span>
            <button
              type="button"
              data-pref-reset
              data-testid="pref-reset-btn"
              class="rex-control rounded-md px-2.5 py-1"
            >
              Reset defaults
            </button>
          </div>
        </div>

        <div class="px-4 pb-4 pt-3 border-t rex-border space-y-2">
          <div class="font-medium">Import Inert Ghostty Theme</div>
          <p class="text-[11px] rex-text-muted">
            Paste <code class="font-mono">key = #rrggbb</code> lines
            (<code class="font-mono">background</code>, <code class="font-mono">foreground</code>,
            optional <code class="font-mono">cursor-color</code>). Validated as data only.
          </p>
          <div :if={@ghostty_import_error} class="text-rose-400 text-[11px]" role="alert">
            {@ghostty_import_error}
          </div>
          <div
            :if={@ghostty_import_notice}
            class="text-emerald-400 text-[11px]"
            role="status"
            data-testid="ghostty-import-notice"
          >
            {@ghostty_import_notice}
          </div>
          <.form
            for={%{}}
            id="ghostty-theme-import-form"
            phx-submit="import_ghostty_theme"
            class="space-y-2"
          >
            <textarea
              id="ghostty-theme-textarea"
              name="theme_text"
              rows="3"
              aria-label="Ghostty theme text"
              placeholder="background = #1e1e2e\nforeground = #cdd6f4\ncursor-color = #f5e0dc"
              data-testid="ghostty-theme-textarea"
              class="rex-input w-full rounded-md p-2 font-mono text-[11px]"
            />
            <div class="flex justify-end">
              <button
                type="submit"
                data-testid="ghostty-theme-submit"
                class="rex-primary rounded-md px-3 py-1"
              >
                Import Theme
              </button>
            </div>
          </.form>
        </div>
      </div>
    </div>
    """
  end

  attr :open, :boolean, required: true
  attr :hosts, :list, default: []
  attr :selected_host_id, :string, default: "local"
  attr :activity_entries, :list, default: []
  attr :activity_counts, :map, default: %{working: 0, attention: 0, finished: 0}
  attr :activity_filter, :string, default: "all"
  attr :recent_done_panes, :any, default: MapSet.new()
  attr :host_form_open, :boolean, default: false
  attr :host_form_editing_id, :string, default: nil
  attr :host_form_kind, :string, default: "ssh"
  attr :host_form, :any, default: nil
  attr :token_usage_form, :map, required: true
  attr :token_usage_problems, :map, default: %{}
  attr :host_test_results, :map, default: %{}
  attr :ssh_statuses, :map, default: %{}
  attr :panel_error, :string, default: nil
  attr :panel_notice, :string, default: nil
  attr :server_version, :map, default: nil

  def activity_and_hosts_drawer(assigns) do
    assigns =
      assign(
        assigns,
        :editing_host,
        assigns.host_form_editing_id &&
          Enum.find(assigns.hosts, &(&1.id == assigns.host_form_editing_id))
      )

    ~H"""
    <div
      :if={@open}
      id="activity-hosts-drawer"
      tabindex="-1"
      data-dismiss-event="close_panel"
      role="dialog"
      aria-modal="true"
      aria-label="Hosts and Activity Center"
      data-testid="activity-drawer"
      class="rex-backdrop fixed inset-0 z-50 backdrop-blur-sm flex justify-end"
    >
      <div class="rex-drawer-panel rex-sidebar flex h-full w-full max-w-md flex-col border-l text-xs">
        <div class="rex-panel-header flex shrink-0 items-center justify-between gap-3 border-b px-5 py-3.5">
          <h2 class="text-sm font-semibold">Hosts &amp; Activity</h2>
          <button
            type="button"
            phx-click="close_panel"
            data-testid="close-activity-btn"
            data-overlay-focus
            class="rex-control min-h-7 rounded-lg px-2.5 cursor-pointer"
          >
            Close
          </button>
        </div>

        <div
          id="hosts-scroll"
          data-preserve-scroll
          class="p-5 border-b rex-border space-y-3 max-h-[58%] overflow-y-auto"
        >
          <div class="flex items-center justify-between">
            <h3 class="text-xs font-semibold uppercase tracking-wider rex-text-muted">Hosts</h3>
            <button
              type="button"
              phx-click={if @host_form_open, do: "close_host_form", else: "open_add_host_form"}
              data-testid="toggle-add-host-btn"
              class="rex-control min-h-7 rounded-lg px-2.5 cursor-pointer"
            >
              {if @host_form_open, do: "Cancel", else: "+ Add Host"}
            </button>
          </div>

          <div
            :if={@panel_error}
            role="alert"
            data-testid="hosts-panel-error"
            class="rex-alert-error rounded-lg px-3 py-2 text-[11px]"
          >
            {@panel_error}
          </div>
          <div
            :if={@panel_notice}
            data-testid="hosts-panel-notice"
            class="rex-alert-notice rounded-lg px-3 py-2 text-[11px]"
          >
            {@panel_notice}
          </div>

          <.form
            :if={@host_form_open && @host_form}
            for={@host_form}
            id="host-profile-form"
            data-testid="host-profile-form"
            phx-change="change_host_form_kind"
            phx-submit="save_host_profile"
            class="rex-card rounded-xl p-3.5 space-y-2.5"
          >
            <%!-- Enter uses the first submit button, which must not be a Test button. --%>
            <button type="submit" class="hidden" tabindex="-1" aria-hidden="true">Save Host</button>
            <div class="text-[11px] font-semibold">
              {if @host_form_editing_id,
                do: "Edit Host (#{@host_form_editing_id})",
                else: "Add Rex Host"}
            </div>
            <div class="grid grid-cols-2 gap-2">
              <label class="space-y-1">
                <span class="text-[10px] rex-text-muted">Host ID</span>
                <input
                  type="text"
                  id="host-input-id"
                  name="host[id]"
                  value={@host_form[:id].value}
                  readonly={not is_nil(@host_form_editing_id)}
                  required
                  placeholder="prod-box"
                  data-testid="host-input-id"
                  class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
                />
              </label>
              <label class="space-y-1">
                <span class="text-[10px] rex-text-muted">Display Name</span>
                <input
                  type="text"
                  id="host-input-name"
                  name="host[name]"
                  value={@host_form[:name].value}
                  required
                  placeholder="Production Box"
                  data-testid="host-input-name"
                  class="rex-input w-full rounded-lg px-2.5 py-1.5 text-[11px]"
                />
              </label>
            </div>

            <label class="block space-y-1">
              <span class="text-[10px] rex-text-muted">Connection Kind</span>
              <select
                id="host-input-kind"
                name="host[kind]"
                data-testid="host-input-kind"
                class="rex-input w-full rounded-lg px-2.5 py-1.5 text-[11px]"
              >
                <option value="ssh" selected={@host_form_kind == "ssh"}>
                  Managed OpenSSH Tunnel
                </option>
                <option value="bridge" selected={@host_form_kind == "bridge"}>
                  Externally Managed Bridge Socket
                </option>
                <option value="local_unix" selected={@host_form_kind == "local_unix"}>
                  Local Unix Socket
                </option>
              </select>
            </label>

            <div :if={@host_form_kind in ["local_unix", "bridge"]} class="space-y-2">
              <label class="block space-y-1">
                <span class="text-[10px] rex-text-muted">
                  Socket Path {if @host_form_editing_id, do: "(leave blank to keep existing)"}
                </span>
                <input
                  type="text"
                  id="host-input-socket-path"
                  name="host[socket_path]"
                  value={@host_form[:socket_path].value}
                  placeholder="/run/rex/rex.sock"
                  data-testid="host-input-socket-path"
                  class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
                />
              </label>
            </div>

            <div :if={@host_form_kind == "ssh"} class="space-y-2">
              <div class="grid grid-cols-3 gap-2">
                <label class="col-span-2 space-y-1">
                  <span class="text-[10px] rex-text-muted">SSH Hostname / IP</span>
                  <input
                    type="text"
                    id="host-input-ssh-host"
                    name="host[ssh_host]"
                    value={@host_form[:ssh_host].value}
                    required
                    placeholder="build.internal"
                    data-testid="host-input-ssh-host"
                    class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
                  />
                </label>
                <label class="space-y-1">
                  <span class="text-[10px] rex-text-muted">Port</span>
                  <input
                    type="number"
                    id="host-input-ssh-port"
                    name="host[ssh_port]"
                    value={@host_form[:ssh_port].value}
                    min="1"
                    max="65535"
                    data-testid="host-input-ssh-port"
                    class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
                  />
                </label>
              </div>
              <div class="grid grid-cols-2 gap-2">
                <label class="space-y-1">
                  <span class="text-[10px] rex-text-muted">SSH User</span>
                  <input
                    type="text"
                    id="host-input-ssh-user"
                    name="host[ssh_user]"
                    value={@host_form[:ssh_user].value}
                    placeholder="rexop"
                    data-testid="host-input-ssh-user"
                    class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
                  />
                </label>
                <label class="space-y-1">
                  <span class="text-[10px] rex-text-muted">
                    Remote Socket {if @editing_host &&
                                        Map.get(@editing_host, :has_remote_socket_path),
                                      do: "(saved — leave blank to keep)",
                                      else: "(optional)"}
                  </span>
                  <input
                    type="text"
                    id="host-input-remote-socket"
                    name="host[remote_socket_path]"
                    value={@host_form[:remote_socket_path].value}
                    placeholder="/run/user/1000/rex/rex.sock"
                    data-testid="host-input-remote-socket"
                    class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
                  />
                </label>
              </div>
              <label class="block space-y-1">
                <span class="text-[10px] rex-text-muted">
                  Mounted Key Path {if @editing_host && Map.get(@editing_host, :has_identity_file),
                    do: "(saved — leave blank to keep)",
                    else: "(file path; never paste private keys)"}
                </span>
                <input
                  type="text"
                  id="host-input-identity-file"
                  name="host[identity_file]"
                  value={@host_form[:identity_file].value}
                  placeholder="/run/keys/rex_ssh_key"
                  data-testid="host-input-identity-file"
                  class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
                />
              </label>
              <p class="text-[10px] rex-text-muted">
                Uses SSH key auth in non-interactive BatchMode (passwords are not supported). In Docker, enter the in-container path.
              </p>
              <label class="flex items-center gap-2 text-[11px] rex-text-secondary cursor-pointer">
                <input
                  type="checkbox"
                  id="host-input-ssh-agent"
                  name="host[use_ssh_agent]"
                  value="true"
                  checked={@host_form[:use_ssh_agent].value in [true, "true"]}
                />
                <span>Allow SSH Agent (SSH_AUTH_SOCK)</span>
              </label>
            </div>

            <label :if={@host_form_kind in ["bridge", "ssh"]} class="block space-y-1">
              <span class="text-[10px] rex-text-muted">
                Pinned Rex Host ID {cond do
                  @editing_host && Map.get(@editing_host, :has_expected_host_id) ->
                    "(saved — leave blank to keep)"

                  @host_form_kind == "ssh" ->
                    "(optional; pin on first test)"

                  true ->
                    "(required)"
                end}
              </span>
              <input
                type="text"
                id="host-input-expected-host-id"
                name="host[expected_host_id]"
                value={@host_form[:expected_host_id].value}
                placeholder="rex-host-id"
                data-testid="host-input-expected-host-id"
                class="rex-input w-full rounded-lg px-2.5 py-1.5 font-mono text-[11px]"
              />
            </label>

            <div
              :if={
                @editing_host &&
                  (Map.get(@editing_host, :has_identity_file) ||
                     Map.get(@editing_host, :has_remote_socket_path) ||
                     (@host_form_kind == "ssh" && Map.get(@editing_host, :has_expected_host_id)))
              }
              class="flex flex-wrap items-center gap-3 text-[10px] rex-text-muted"
            >
              <label
                :if={Map.get(@editing_host, :has_identity_file)}
                class="inline-flex items-center gap-1 cursor-pointer"
              >
                <input type="checkbox" name="host[clear_identity_file]" value="true" />
                <span>Clear key path</span>
              </label>
              <label
                :if={Map.get(@editing_host, :has_remote_socket_path)}
                class="inline-flex items-center gap-1 cursor-pointer"
              >
                <input type="checkbox" name="host[clear_remote_socket_path]" value="true" />
                <span>Clear remote socket</span>
              </label>
              <label
                :if={@host_form_kind == "ssh" && Map.get(@editing_host, :has_expected_host_id)}
                class="inline-flex items-center gap-1 cursor-pointer"
              >
                <input type="checkbox" name="host[clear_expected_host_id]" value="true" />
                <span>Clear pinned ID</span>
              </label>
            </div>

            <.token_usage_fields form={@token_usage_form} />

            <div class="flex justify-end gap-2 pt-1">
              <button
                type="button"
                phx-click="close_host_form"
                class="rex-control rounded-lg px-3 py-1.5 text-[11px] cursor-pointer"
              >
                Cancel
              </button>
              <button
                type="submit"
                data-testid="save-host-btn"
                class="rex-primary rounded-lg px-3 py-1.5 text-[11px] cursor-pointer"
              >
                Save Host
              </button>
            </div>
          </.form>

          <div :if={@hosts == []} class="py-4 text-center rex-text-muted">
            No Rex hosts configured. Click "+ Add Host" to add a local, bridge, or SSH backend.
          </div>

          <div class="space-y-2.5">
            <div
              :for={host <- @hosts}
              data-testid={"host-item-#{host.id}"}
              class={[
                "rounded-xl px-3 py-2.5 space-y-2",
                if(@selected_host_id == host.id,
                  do: "rex-card rex-card-active",
                  else: "rex-card"
                )
              ]}
            >
              <div class="flex items-start justify-between gap-2">
                <div class="min-w-0">
                  <div class="flex items-center gap-1.5 flex-wrap">
                    <span class="font-medium truncate">{host.name}</span>
                    <span
                      :if={Map.get(host, :default?)}
                      data-testid={"default-badge-#{host.id}"}
                      class="rex-badge-info rounded-md px-1.5 py-0.25 text-[9px] font-medium"
                    >
                      Default
                    </span>
                    <span class="rex-badge rounded-md px-1.5 py-0.25 text-[9px] uppercase">
                      {host.kind}
                    </span>
                  </div>
                  <div class="text-[10px] rex-text-muted font-mono truncate mt-0.5">
                    {host.id}
                    <span :if={host.kind == :ssh}>
                      · {if host[:ssh_user], do: "#{host[:ssh_user]}@", else: ""}{host[:ssh_host]}:{host[
                        :ssh_port
                      ]}
                    </span>
                  </div>
                  <div
                    :if={@selected_host_id == host.id && is_map(@server_version)}
                    class="text-[10px] text-[var(--rex-mint-text)] mt-0.5"
                  >
                    Rex {@server_version["rex_version"]} · API rev {@server_version["api_revision"]}
                  </div>
                  <div
                    :if={Map.get(@ssh_statuses, host.id)}
                    class="text-[10px] rex-text-muted mt-0.5"
                  >
                    Tunnel:
                    <span class="font-mono rex-text-secondary">{@ssh_statuses[host.id].status}</span>
                    <span :if={@ssh_statuses[host.id].error} class="text-[var(--rex-danger-text)]">
                      ({format_ssh_status_error(@ssh_statuses[host.id].error)})
                    </span>
                  </div>
                  <div
                    :if={@token_usage_problems[host.id]}
                    data-testid={"token-usage-problem-#{host.id}"}
                    class="text-[10px] rex-text-muted mt-0.5"
                  >
                    Token usage:
                    <span class="text-[var(--rex-danger-text)]">
                      {@token_usage_problems[host.id]}
                    </span>
                  </div>
                </div>
                <span class="rex-badge-accent shrink-0 rounded-md px-2 py-0.5 text-[10px] font-medium">
                  {if @selected_host_id == host.id,
                    do: "Active",
                    else: if(host.enabled?, do: "Ready", else: "Disabled")}
                </span>
              </div>

              <div class="flex items-center gap-1.5 flex-wrap">
                <button
                  :if={host.enabled? && @selected_host_id != host.id}
                  type="button"
                  phx-click="select_host"
                  phx-value-host_id={host.id}
                  data-testid={"select-host-#{host.id}"}
                  class="rex-control rounded-md px-2 py-0.5 text-[10px] cursor-pointer"
                >
                  Select
                </button>
                <button
                  type="button"
                  phx-click="test_host_connection"
                  phx-value-host_id={host.id}
                  data-testid={"test-host-#{host.id}"}
                  class="rex-control rounded-md px-2 py-0.5 text-[10px] cursor-pointer"
                >
                  Test
                </button>
                <button
                  :if={host.kind == :ssh}
                  type="button"
                  phx-click="connect_ssh_host"
                  phx-value-host_id={host.id}
                  data-testid={"connect-ssh-#{host.id}"}
                  class="rex-badge-accent rounded-md px-2 py-0.5 text-[10px] hover:opacity-85 cursor-pointer"
                >
                  Connect
                </button>
                <button
                  :if={host.kind == :ssh && Map.has_key?(@ssh_statuses, host.id)}
                  type="button"
                  phx-click="disconnect_ssh_host"
                  phx-value-host_id={host.id}
                  data-testid={"disconnect-ssh-#{host.id}"}
                  class="rex-control rounded-md px-2 py-0.5 text-[10px] cursor-pointer"
                >
                  Disconnect
                </button>
                <button
                  :if={host.kind == :ssh}
                  type="button"
                  phx-click="reset_ssh_trust"
                  phx-value-host_id={host.id}
                  data-confirm={"Reset stored SSH host-key trust for #{host.name}?"}
                  data-testid={"reset-trust-#{host.id}"}
                  class="rex-badge-warn rounded-md px-2 py-0.5 text-[10px] hover:opacity-85 cursor-pointer"
                >
                  Reset Trust
                </button>
                <button
                  :if={host.enabled? && not Map.get(host, :default?, false)}
                  type="button"
                  phx-click="set_default_host"
                  phx-value-host_id={host.id}
                  data-testid={"set-default-host-#{host.id}"}
                  class="rex-control rounded-md px-2 py-0.5 text-[10px] cursor-pointer"
                >
                  Set Default
                </button>
                <button
                  type="button"
                  phx-click="open_edit_host_form"
                  phx-value-host_id={host.id}
                  data-testid={"edit-host-#{host.id}"}
                  class="rex-control rounded-md px-2 py-0.5 text-[10px] cursor-pointer"
                >
                  Edit
                </button>
                <button
                  :if={not Map.get(host, :default?, false)}
                  type="button"
                  phx-click="remove_host_profile"
                  phx-value-host_id={host.id}
                  data-confirm={"Remove host profile #{host.name}?"}
                  data-testid={"remove-host-#{host.id}"}
                  class="rex-btn-danger rounded-md px-2 py-0.5 text-[10px] cursor-pointer"
                >
                  Remove
                </button>
              </div>

              <%= case Map.get(@host_test_results, host.id) do %>
                <% %{status: :ok} = res -> %>
                  <div
                    data-testid={"host-test-ok-#{host.id}"}
                    class="rex-alert-notice rounded-lg px-2.5 py-1.5 text-[10px] space-y-1.5"
                  >
                    <div>
                      Connected · Rex {res.rex_version || "?"} · API rev {res.api_revision || "?"}
                    </div>
                    <div :if={
                      res.observed_host_id && host.kind == :ssh &&
                        not Map.get(host, :has_expected_host_id, false)
                    }>
                      <div class="font-mono break-all" data-testid={"observed-rex-id-#{host.id}"}>
                        {res.observed_host_id}
                      </div>
                      <button
                        type="button"
                        phx-click="pin_rex_host_id"
                        phx-value-host_id={host.id}
                        phx-value-observed_host_id={res.observed_host_id}
                        data-testid={"pin-rex-id-#{host.id}"}
                        class="rex-primary mt-1 rounded-md px-2 py-0.5 text-[10px] cursor-pointer"
                      >
                        Pin Observed Rex Host ID
                      </button>
                    </div>
                  </div>
                <% %{status: :pending_host_key, key_info: key_info} -> %>
                  <div
                    data-testid={"host-key-approval-#{host.id}"}
                    class="rex-alert-warn rounded-lg px-2.5 py-2 text-[10px] space-y-1.5"
                  >
                    <div class="font-semibold">Approve SSH Host Key ({key_info.key_type})</div>
                    <div class="font-mono break-all opacity-90">{key_info.fingerprint}</div>
                    <button
                      type="button"
                      phx-click="approve_ssh_host_key"
                      phx-value-host_id={host.id}
                      data-testid={"approve-host-key-#{host.id}"}
                      class="rounded-md bg-amber-600 px-2.5 py-1 text-[10px] font-medium text-white hover:bg-amber-500 cursor-pointer"
                    >
                      Approve &amp; Trust Host Key
                    </button>
                  </div>
                <% %{status: :error, message: msg} -> %>
                  <div
                    data-testid={"host-test-error-#{host.id}"}
                    class="rex-alert-error rounded-lg px-2.5 py-1.5 text-[10px]"
                  >
                    {msg}
                  </div>
                <% _ -> %>
              <% end %>
            </div>
          </div>
        </div>

        <div class="p-4 flex-1 flex flex-col min-h-0 space-y-3">
          <div class="flex items-center justify-between gap-2">
            <h3 class="text-xs font-semibold uppercase tracking-wider rex-text-muted">
              Program Activity
            </h3>
            <div class="flex items-center gap-2">
              <button
                type="button"
                phx-click="open_panel"
                phx-value-panel="appearance"
                data-testid="activity-sound-settings-btn"
                title="Configure activity sound alerts"
                class="rex-quiet-control inline-flex items-center gap-1 rounded px-1.5 py-0.5 text-[10px] cursor-pointer"
              >
                <.ui_icon name={:sound} class="size-3" />
                <span>Sound alerts</span>
              </button>
              <span class="text-[10px] font-mono rex-text-muted">
                {@activity_counts.working + @activity_counts.attention + @activity_counts.finished} tracked
              </span>
            </div>
          </div>

          <div
            class="flex flex-wrap items-center gap-1.5"
            role="group"
            aria-label="Filter activity by status"
          >
            <button
              :for={
                {val, label, dot_class, count} <- [
                  {"all", "All", nil, nil},
                  {"working", "Working", "bg-sky-400", @activity_counts.working},
                  {"attention", "Attention", "bg-amber-400", @activity_counts.attention},
                  {"finished", "Done", "bg-emerald-400", @activity_counts.finished}
                ]
              }
              type="button"
              aria-pressed={to_string(@activity_filter == val)}
              phx-click="filter_activity"
              phx-value-group={val}
              data-testid={"activity-filter-#{val}"}
              class={[
                "inline-flex items-center gap-1.5 rounded-md border px-2 py-1 text-[11px] font-medium cursor-pointer transition-colors",
                if(@activity_filter == val,
                  do: "rex-tab-selected",
                  else: "rex-control"
                )
              ]}
            >
              <span :if={dot_class} class={["size-1.5 rounded-full", dot_class]} aria-hidden="true" />
              <span>{label}</span>
              <span
                :if={val != "all"}
                class="rounded px-1 text-[10px] font-mono opacity-80"
              >
                {count}
              </span>
            </button>
          </div>

          <div
            id="activity-scroll"
            data-preserve-scroll={@activity_filter}
            class="flex-1 overflow-y-auto space-y-2 pr-0.5"
          >
            <div
              :if={@activity_entries == []}
              class="rex-card rounded-lg px-4 py-8 text-center text-xs rex-text-muted"
            >
              No reported program status records{if @activity_filter != "all",
                do: " in this filter",
                else: " yet"}.
            </div>
            <div
              :for={entry <- @activity_entries}
              data-testid={"activity-entry-#{entry.block_id}"}
              data-state={activity_state_key(entry.state)}
              class={[
                "rex-activity-card rounded-lg px-3 py-2.5 flex items-center justify-between gap-2.5",
                if(entry.stale? || entry.muted?, do: "opacity-75")
              ]}
            >
              <div class="min-w-0 space-y-1">
                <div class="flex flex-wrap items-center gap-1.5">
                  <span
                    data-state={activity_state_key(entry.state)}
                    data-recent-done={
                      activity_state_key(entry.state) == "done" && not entry.stale? &&
                        MapSet.member?(@recent_done_panes, {entry.host_id, entry.block_id})
                    }
                    data-testid={"activity-state-#{entry.block_id}"}
                    class="rex-activity-badge inline-flex items-center gap-1 rounded-full px-2 py-0.5 text-[10px] font-medium capitalize"
                  >
                    <.ui_icon
                      :if={activity_state_key(entry.state) == "working" && not entry.stale?}
                      name={:working_spinner}
                      class="rex-working-spinner size-2.5 shrink-0"
                    />
                    <span
                      :if={activity_state_key(entry.state) != "working" || entry.stale?}
                      class="size-1.5 rounded-full bg-current"
                      aria-hidden="true"
                    />
                    {entry.state}
                  </span>
                  <span class="rex-kbd rounded px-1.5 py-0.5 text-[10px] font-mono">
                    {entry.host_id}
                  </span>
                  <span
                    :if={is_binary(entry[:program_key]) && entry[:program_key] != ""}
                    class="text-[10px] font-mono rex-text-muted truncate max-w-[120px]"
                    title={entry[:program_key]}
                  >
                    {entry[:program_key]}
                  </span>
                  <span
                    :if={entry.stale?}
                    class="rounded border border-amber-600/50 bg-amber-500/15 px-1.5 py-0.25 text-[9px] font-medium text-amber-400"
                  >
                    Stale
                  </span>
                  <span
                    :if={entry.muted?}
                    class="rounded border rex-border px-1.5 py-0.25 text-[9px] rex-text-muted"
                  >
                    Muted
                  </span>
                </div>
                <div
                  class="text-xs rex-text-secondary truncate"
                  title={entry.summary || entry.block_id}
                >
                  {entry.summary || entry.block_id}
                </div>
              </div>
              <button
                type="button"
                phx-click="jump_to_activity"
                phx-value-host_id={entry.host_id}
                phx-value-session_id={entry.session_id}
                phx-value-block_id={entry.block_id}
                class="rex-control shrink-0 rounded-md px-2.5 py-1 text-[11px] font-medium cursor-pointer"
              >
                Focus
              </button>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr :open, :boolean, required: true
  attr :forwards, :list, default: []
  attr :detected_ports, :list, default: []
  attr :transfers, :list, default: []
  attr :selected_session_id, :string, default: nil
  attr :focused_block_id, :string, default: nil
  attr :panel_error, :string, default: nil
  attr :panel_notice, :string, default: nil

  def forwards_and_transfers_modal(assigns) do
    ~H"""
    <div
      :if={@open}
      id="forwards-transfers-modal"
      tabindex="-1"
      data-dismiss-event="close_panel"
      role="dialog"
      aria-modal="true"
      aria-label="Port Forwards and File Downloads"
      data-testid="forwards-modal"
      class="rex-backdrop fixed inset-0 z-50 backdrop-blur-sm flex items-center justify-center p-4"
    >
      <div
        id="forwards-transfers-scroll"
        data-preserve-scroll
        class="rex-panel w-full max-w-xl max-h-[90dvh] overflow-y-auto rounded-2xl border text-xs"
      >
        <div class="rex-panel-header px-5 py-3.5 border-b flex items-center justify-between gap-3">
          <div>
            <h2 class="text-sm font-semibold">Loopback Forwards &amp; File Transfers</h2>
            <p class="text-[11px] rex-text-muted">
              Scoped to your authenticated operator session; cleaned up automatically on logout.
            </p>
          </div>
          <button
            type="button"
            phx-click="close_panel"
            data-testid="close-forwards-btn"
            data-overlay-focus
            class="rex-control min-h-7 rounded-lg px-2.5 cursor-pointer"
          >
            Close
          </button>
        </div>

        <div class="p-5 space-y-5">
          <div
            :if={@panel_error}
            role="alert"
            class="rex-alert-error rounded-lg px-3 py-2"
          >
            {@panel_error}
          </div>
          <div
            :if={@panel_notice}
            role="status"
            class="rex-alert-notice rounded-lg px-3 py-2"
          >
            {@panel_notice}
          </div>

          <div class="space-y-2.5">
            <div class="flex items-center justify-between">
              <div class="font-medium">IPv4 Loopback Port Forward (127.0.0.1 only)</div>
              <button
                type="button"
                phx-click="refresh_detected_ports"
                data-testid="refresh-ports-btn"
                class="rex-control rounded-md px-2 py-0.5 text-[10px] cursor-pointer"
              >
                Refresh Ports
              </button>
            </div>
            <.form
              for={%{}}
              id="create-loopback-forward-form"
              phx-submit="create_loopback_forward"
              class="flex items-center gap-2"
            >
              <input
                id="forward-target-port"
                type="number"
                name="target_port"
                min="1"
                max="65535"
                placeholder="Target port (e.g. 3000)"
                aria-label="Target port"
                required
                data-testid="forward-target-port"
                class="rex-input flex-1 rounded-lg px-2.5 py-1.5"
              />
              <input
                id="forward-listen-port"
                type="number"
                name="listen_port"
                min="0"
                max="65535"
                value="0"
                placeholder="Local port (0=auto)"
                aria-label="Local listen port"
                data-testid="forward-listen-port"
                class="rex-input w-32 rounded-lg px-2.5 py-1.5"
              />
              <button
                type="submit"
                disabled={is_nil(@selected_session_id)}
                data-testid="create-forward-btn"
                class="rex-primary rounded-lg px-3 py-1.5 cursor-pointer"
              >
                Add Forward
              </button>
            </.form>
            <p class="text-[10px] rex-text-muted">
              Reverse forwarding and same-origin iframe previews are disabled to preserve RexWeb's CSP and cookie origin boundary.
            </p>

            <div
              :if={@detected_ports != []}
              data-testid="detected-ports"
              class="flex flex-wrap items-center gap-1.5 pt-1"
            >
              <span class="text-[10px] rex-text-muted">Detected in pane:</span>
              <button
                :for={p <- @detected_ports}
                type="button"
                phx-click="create_loopback_forward"
                phx-value-target_port={p.port}
                phx-value-listen_port="0"
                data-testid={"quick-forward-#{p.port}"}
                class="rex-badge-accent rounded-md px-2 py-0.5 font-mono text-[10px] hover:opacity-85 cursor-pointer"
              >
                + :{p.port}<span :if={p.process}> ({p.process})</span>
              </button>
            </div>

            <div
              id="forwards-scroll"
              data-preserve-scroll
              class="space-y-1.5 max-h-40 overflow-y-auto"
            >
              <div :if={@forwards == []} class="rex-text-muted py-2">
                No active loopback forwards.
              </div>
              <div
                :for={fwd <- @forwards}
                data-testid={"forward-row-#{fwd.id}"}
                class="rex-card rounded-xl px-3 py-2 flex items-center justify-between gap-2"
              >
                <div class="min-w-0">
                  <div class="font-mono flex items-center gap-2">
                    <span>
                      {fwd.listen_host}:{fwd.listen_port} → {fwd.target_host}:{fwd.target_port}
                    </span>
                    <span class="rex-badge rounded px-1.5 py-0.25 text-[10px]">
                      {fwd.status}
                    </span>
                    <span
                      :if={fwd.cleanup_status == :cleanup_unknown}
                      class="rex-badge-warn rounded px-1.5 py-0.25 text-[10px]"
                    >
                      cleanup_unknown
                    </span>
                  </div>
                  <div class="text-[10px] rex-text-muted truncate">{fwd.instructions}</div>
                </div>
                <button
                  type="button"
                  phx-click="close_loopback_forward"
                  phx-value-forward_id={fwd.id}
                  data-testid={"close-forward-#{fwd.id}"}
                  class="rex-btn-danger shrink-0 rounded-md px-2.5 py-1 cursor-pointer"
                >
                  Close
                </button>
              </div>
            </div>
          </div>

          <div class="pt-4 border-t rex-border space-y-2.5">
            <div class="font-medium">Single-File Downloads (Linux · RexEx.Files)</div>
            <p class="text-[11px] rex-text-muted leading-relaxed">
              Downloads an explicit absolute path through the focused terminal into a private staged file with a single-use
              <code class="font-mono">/downloads/:token</code>
              link. Uploads remain blocked pending a safe no-overwrite SDK contract.
            </p>
            <.form
              for={%{}}
              id="start-file-download-form"
              phx-submit="start_file_download"
              class="flex items-center gap-2"
            >
              <input
                id="download-remote-path"
                type="text"
                name="remote_path"
                placeholder="/absolute/path/to/file.log"
                aria-label="Remote file path"
                data-testid="download-path-input"
                class="rex-input flex-1 rounded-lg px-2.5 py-1.5 font-mono"
              />
              <button
                type="submit"
                disabled={is_nil(@selected_session_id) or is_nil(@focused_block_id)}
                data-testid="start-download-btn"
                class="rex-primary rounded-lg px-3 py-1.5 cursor-pointer"
              >
                Download
              </button>
            </.form>

            <div
              :if={@transfers != []}
              id="transfers-scroll"
              data-preserve-scroll
              class="space-y-1.5 max-h-36 overflow-y-auto"
            >
              <div
                :for={tr <- @transfers}
                data-testid={"transfer-row-#{tr.id}"}
                class="rex-card rounded-xl px-3 py-2 flex items-center justify-between gap-2"
              >
                <div class="min-w-0">
                  <div class="font-mono truncate">
                    {tr.filename} · <span class="rex-text-muted">{tr.status}</span>
                  </div>
                  <div
                    :if={tr.status == :ready}
                    class="text-[10px] text-[var(--rex-mint-text)] truncate"
                  >
                    {tr.bytes} bytes · sha256: {String.slice(tr.sha256 || "", 0, 16)}…
                  </div>
                  <div
                    :if={tr.status == :failed}
                    class="text-[10px] text-[var(--rex-danger-text)] truncate"
                  >
                    {tr.error}
                  </div>
                </div>
                <div class="flex items-center gap-1.5 shrink-0">
                  <a
                    :if={tr.status == :ready && tr.download_token}
                    href={"/downloads/#{tr.download_token}"}
                    data-testid={"download-link-#{tr.id}"}
                    class="rex-primary rounded-md px-2.5 py-1 text-[10px]"
                  >
                    Save File
                  </a>
                  <button
                    :if={tr.status in [:downloading, :ready]}
                    type="button"
                    phx-click="cancel_file_download"
                    phx-value-transfer_id={tr.id}
                    class="rex-btn-danger rounded-md px-2.5 py-1 text-[10px] cursor-pointer"
                  >
                    Cancel
                  </button>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  def mobile_toolbar(assigns) do
    ~H"""
    <div
      id="mobile-modifier-toolbar"
      phx-hook="MobileToolbarHook"
      phx-update="ignore"
      role="toolbar"
      aria-label="Touch terminal modifier keys"
      data-testid="mobile-toolbar"
      class="rex-status-bar lg:hidden shrink-0 border-t px-2 pt-1.5 rex-safe-bottom flex items-center gap-1.5 overflow-x-auto rex-no-scrollbar text-xs font-mono select-none"
    >
      <button
        type="button"
        data-mobile-key="Esc"
        class="rex-control shrink-0 min-h-[40px] min-w-[42px] rounded-md px-2.5 active:opacity-80"
      >
        Esc
      </button>
      <button
        type="button"
        data-mobile-key="Tab"
        class="rex-control shrink-0 min-h-[40px] min-w-[42px] rounded-md px-2.5 active:opacity-80"
      >
        Tab
      </button>
      <button
        type="button"
        data-mobile-mod="Ctrl"
        aria-pressed="false"
        class="rex-control shrink-0 min-h-[40px] min-w-[46px] rounded-md px-2.5"
      >
        Ctrl
      </button>
      <button
        type="button"
        data-mobile-mod="Alt"
        aria-pressed="false"
        class="rex-control shrink-0 min-h-[40px] min-w-[42px] rounded-md px-2.5"
      >
        Alt
      </button>
      <button
        type="button"
        data-mobile-key="Interrupt"
        class="shrink-0 min-h-[40px] min-w-[42px] rounded-md border border-rose-700/70 bg-rose-950/60 px-2.5 text-rose-200 active:bg-rose-800"
      >
        ^C
      </button>
      <button
        type="button"
        data-mobile-key="ArrowLeft"
        aria-label="Left arrow"
        class="rex-control shrink-0 min-h-[40px] min-w-[40px] rounded-md px-2 active:opacity-80"
      >
        ←
      </button>
      <button
        type="button"
        data-mobile-key="ArrowDown"
        aria-label="Down arrow"
        class="rex-control shrink-0 min-h-[40px] min-w-[40px] rounded-md px-2 active:opacity-80"
      >
        ↓
      </button>
      <button
        type="button"
        data-mobile-key="ArrowUp"
        aria-label="Up arrow"
        class="rex-control shrink-0 min-h-[40px] min-w-[40px] rounded-md px-2 active:opacity-80"
      >
        ↑
      </button>
      <button
        type="button"
        data-mobile-key="ArrowRight"
        aria-label="Right arrow"
        class="rex-control shrink-0 min-h-[40px] min-w-[40px] rounded-md px-2 active:opacity-80"
      >
        →
      </button>
      <button
        type="button"
        data-mobile-key="Home"
        class="rex-control shrink-0 min-h-[40px] min-w-[44px] rounded-md px-2 active:opacity-80"
      >
        Home
      </button>
      <button
        type="button"
        data-mobile-key="End"
        class="rex-control shrink-0 min-h-[40px] min-w-[42px] rounded-md px-2 active:opacity-80"
      >
        End
      </button>
      <button
        type="button"
        data-mobile-key="PageUp"
        class="rex-control shrink-0 min-h-[40px] min-w-[44px] rounded-md px-2 active:opacity-80"
      >
        PgUp
      </button>
      <button
        type="button"
        data-mobile-key="PageDown"
        class="rex-control shrink-0 min-h-[40px] min-w-[44px] rounded-md px-2 active:opacity-80"
      >
        PgDn
      </button>
      <button
        type="button"
        data-mobile-copy="true"
        data-testid="mobile-copy-btn"
        class="rex-primary shrink-0 min-h-[40px] min-w-[48px] rounded-md px-2.5"
      >
        Copy
      </button>
      <button
        type="button"
        data-mobile-font="-1"
        aria-label="Decrease terminal font size"
        class="rex-control shrink-0 min-h-[40px] min-w-[40px] rounded-md px-2 active:opacity-80"
      >
        A-
      </button>
      <button
        type="button"
        data-mobile-font="1"
        aria-label="Increase terminal font size"
        class="rex-control shrink-0 min-h-[40px] min-w-[40px] rounded-md px-2 active:opacity-80"
      >
        A+
      </button>
    </div>
    """
  end

  defp activity_state_key(state) when is_atom(state),
    do: state |> Atom.to_string() |> activity_state_key()

  defp activity_state_key(state) when is_binary(state) do
    case String.downcase(String.trim(state)) do
      s when s in ["working", "running", "busy"] -> "working"
      s when s in ["done", "finished", "completed"] -> "done"
      s when s in ["blocked", "waiting", "needs_input"] -> "blocked"
      s when s in ["error", "failed"] -> "error"
      s when s in ["idle"] -> "idle"
      _ -> "other"
    end
  end

  defp activity_state_key(_), do: "other"

  defp format_ssh_status_error({:host_key_changed, _}), do: "host_key_changed"
  defp format_ssh_status_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_ssh_status_error(reason) when is_binary(reason), do: reason
  defp format_ssh_status_error(_), do: "tunnel_error"
end
