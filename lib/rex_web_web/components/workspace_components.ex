defmodule RexWebWeb.WorkspaceComponents do
  @moduledoc """
  Functional components for the recursive split-pane terminal workspace.
  """

  use Phoenix.Component
  import RexWebWeb.Icons

  alias RexWeb.Layout

  attr :node, :any, required: true
  attr :dockable, :boolean, default: false
  attr :dock_in_new_tab, :boolean, default: false
  attr :host_id, :string, default: "local"
  attr :session_id, :string, required: true
  attr :focused_block_id, :string, default: nil
  attr :program_statuses, :map, default: %{}
  attr :recent_done_blocks, :any, default: MapSet.new()
  attr :search_block_id, :string, default: nil
  attr :search_query, :string, default: ""
  attr :mobile_focus_only, :boolean, default: false

  def layout_node(%{node: nil} = assigns) do
    ~H"""
    <div class="flex-1 flex items-center justify-center text-xs rex-text-muted">
      Empty window layout.
    </div>
    """
  end

  def layout_node(%{node: {:leaf, block}} = assigns) do
    assigns =
      assign(assigns,
        block: block,
        focused?: assigns.focused_block_id == block.id,
        program_status: Map.get(assigns.program_statuses, block.id),
        searching?: assigns.search_block_id == block.id
      )

    ~H"""
    <div
      id={"pane-frame-#{@block.id}"}
      data-testid={"pane-#{@block.id}"}
      data-pane-drop-target={unless @dockable, do: @block.id}
      class={[
        "rex-pane group/pane relative flex-1 flex-col min-w-0 min-h-0 border-0 lg:border lg:rounded-xl lg:overflow-hidden",
        if(@mobile_focus_only && not @focused?, do: "hidden lg:flex", else: "flex"),
        if(@focused?, do: "rex-pane-focused")
      ]}
    >
      <div
        draggable="true"
        data-pane-drag-handle={@block.id}
        class="rex-pane-header flex shrink-0 items-center justify-between gap-x-2 border-b px-2.5 text-xs select-none lg:cursor-grab lg:active:cursor-grabbing"
      >
        <div class="rex-pane-meta flex min-w-0 items-center gap-2">
          <span
            :if={@block.terminal?}
            id={"pane-dot-#{@block.id}"}
            phx-update="ignore"
            data-pane-dot={@block.id}
            aria-hidden="true"
            class="rex-pane-dot shrink-0"
          />
          <span
            :if={!@block.terminal?}
            aria-hidden="true"
            class={[
              "inline-block size-1.5 rounded-full shrink-0",
              if(@focused?, do: "bg-[var(--rex-mint)]", else: "bg-[var(--rex-text-muted)]")
            ]}
          />
          <span class="min-w-0 truncate font-medium" title={@block.id}>
            {@block.label}
          </span>
          <.agent_status
            state={@program_status}
            recent_done?={MapSet.member?(@recent_done_blocks, @block.id)}
            test_id={"program-status-#{@block.id}"}
          />
          <span
            :if={@block.terminal?}
            id={"pane-permission-#{@block.id}"}
            phx-update="ignore"
            data-pane-ro={@block.id}
            hidden
            class="rex-badge-warn inline-flex items-center gap-1 rounded-md px-1.5 py-0.5 text-[10px] shrink-0"
          >
            Read-only
            <button
              type="button"
              phx-click="takeover_block"
              phx-value-block_id={@block.id}
              class="underline hover:opacity-80 cursor-pointer"
            >
              Take over
            </button>
          </span>
          <span
            :if={@block.terminal?}
            id={"pane-status-#{@block.id}"}
            phx-update="ignore"
            data-pane-status={@block.id}
            data-testid={"pane-status-#{@block.id}"}
            class="rex-pane-status min-w-0 truncate text-[11px] rex-text-muted"
          >
            Connecting…
          </span>
          <span
            :if={@block.terminal?}
            id={"pane-notice-#{@block.id}"}
            phx-update="ignore"
            data-pane-notice={@block.id}
            role="status"
            class="rex-pane-notice truncate text-[11px]"
          />
          <span
            :if={@block.terminal?}
            id={"pane-history-#{@block.id}"}
            phx-update="ignore"
            data-pane-history={@block.id}
            hidden
            class="rex-text-muted shrink-0 text-[10px]"
          >
            History limit reached
          </span>
          <span
            :if={@block.terminal?}
            id={"pane-size-#{@block.id}"}
            phx-update="ignore"
            data-pane-size={@block.id}
            data-testid={"pane-size-#{@block.id}"}
            class="rex-pane-size hidden sm:inline shrink-0 font-mono text-[10px] rex-text-muted"
          >
            --×--
          </span>
        </div>

        <div
          id={"pane-actions-#{@block.id}"}
          data-preserve-scroll
          class={[
            "rex-pane-actions rex-no-scrollbar flex shrink-0 items-center gap-0.5 transition-opacity",
            if(not @focused?,
              do:
                "lg:opacity-60 lg:group-hover/pane:opacity-100 lg:group-focus-within/pane:opacity-100"
            )
          ]}
        >
          <button
            :if={@dockable}
            type="button"
            phx-click="dock_block"
            phx-value-block_id={@block.id}
            title={if @dock_in_new_tab, do: "Dock pane in a new tab", else: "Dock pane"}
            data-testid={"dock-pane-#{@block.id}"}
            class="rex-quiet-control rounded px-1.5 py-1 text-[10px]"
          >
            {if @dock_in_new_tab, do: "Dock in new tab", else: "Dock"}
          </button>
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="toggle_search"
            phx-value-block_id={@block.id}
            title="Search scrollback"
            aria-label="Search scrollback"
            class="rex-quiet-control inline-flex size-6 shrink-0 items-center justify-center rounded"
          >
            <.ui_icon name={:search} class="size-3.5" />
          </button>
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="zoom_block"
            phx-value-block_id={@block.id}
            title="Toggle zoom"
            aria-label="Toggle zoom"
            class="rex-quiet-control inline-flex size-6 shrink-0 items-center justify-center rounded"
          >
            <.ui_icon name={:zoom} class="size-3.5" />
          </button>
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="split_block"
            phx-value-block_id={@block.id}
            phx-value-direction="horizontal"
            title="Split Right"
            aria-label="Split Right"
            data-testid={"split-right-#{@block.id}"}
            class="rex-quiet-control inline-flex size-6 shrink-0 items-center justify-center rounded"
          >
            <.ui_icon name={:split_h} class="size-3.5" />
          </button>
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="split_block"
            phx-value-block_id={@block.id}
            phx-value-direction="vertical"
            title="Split Down"
            aria-label="Split Down"
            data-testid={"split-down-#{@block.id}"}
            class="rex-quiet-control inline-flex size-6 shrink-0 items-center justify-center rounded"
          >
            <.ui_icon name={:split_v} class="size-3.5" />
          </button>
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="resnapshot_block"
            phx-value-block_id={@block.id}
            title="Resnapshot terminal"
            aria-label="Resnapshot terminal"
            class="rex-quiet-control inline-flex size-6 shrink-0 items-center justify-center rounded"
          >
            <.ui_icon name={:refresh} class="size-3.5" />
          </button>
          <button
            type="button"
            phx-click="close_block"
            phx-value-block_id={@block.id}
            title="Close pane"
            aria-label="Close pane"
            data-testid={"close-pane-#{@block.id}"}
            class="rex-quiet-control inline-flex size-6 shrink-0 items-center justify-center rounded hover:text-rose-300"
          >
            <.ui_icon name={:close} class="size-3.5" />
          </button>
        </div>
      </div>

      <div
        :if={@block.terminal? && @searching?}
        class="rex-pane-header shrink-0 border-b px-2 py-1 text-xs"
      >
        <.form
          for={%{}}
          id={"pane-search-form-#{@block.id}"}
          phx-submit="search_next"
          data-escape-scope
          class="flex min-w-0 flex-wrap items-center gap-1.5"
        >
          <input type="hidden" name="block_id" value={@block.id} />
          <input
            type="text"
            name="query"
            value={@search_query}
            placeholder="Find in terminal…"
            autofocus
            aria-label="Find in terminal"
            class="rex-filter min-w-0 flex-1 basis-24 rounded-md px-2 py-1 text-base lg:text-xs"
          />
          <button
            type="submit"
            class="rex-control rounded-md px-2 py-0.5 text-[11px]"
          >
            Next
          </button>
          <button
            type="button"
            phx-click="search_prev"
            phx-value-block_id={@block.id}
            class="rex-control rounded-md px-2 py-0.5 text-[11px]"
          >
            Prev
          </button>
          <button
            type="button"
            phx-click="toggle_search"
            phx-value-block_id={@block.id}
            aria-label="Close scrollback search"
            data-escape-dismiss
            class="rex-quiet-control inline-flex size-6 items-center justify-center rounded"
          >
            <.ui_icon name={:close} class="size-3.5" />
          </button>
        </.form>
      </div>

      <div
        :if={@block.terminal?}
        id={"terminal-pane-#{@host_id}-#{@block.id}"}
        phx-hook="TerminalHook"
        phx-update="ignore"
        data-host-id={@host_id}
        data-session-id={@session_id}
        data-block-id={@block.id}
        data-scrollback-lines={RexWeb.Config.terminal_scrollback_lines()}
        data-focused={to_string(@focused?)}
        data-testid={"terminal-host-#{@block.id}"}
        class="rex-terminal-host flex-1 min-w-0 min-h-0 p-1 lg:p-1.5 overflow-auto lg:overflow-hidden"
      >
      </div>

      <div
        :if={@block.terminal?}
        id={"pane-clipboard-status-#{@block.id}"}
        phx-update="ignore"
        data-pane-clipboard-status
        role="status"
        aria-atomic="true"
        class="rex-panel pointer-events-none absolute bottom-3 right-3 z-10 rounded-lg border px-2.5 py-1 text-[11px] font-medium empty:opacity-0"
      />

      <div
        :if={!@block.terminal?}
        class="flex-1 flex flex-col items-center justify-center p-6 text-center text-xs rex-text-muted"
      >
        <div class="font-medium rex-text-secondary mb-1">Unsupported Rex Block</div>
        <div>
          Flavor:
          <code class="font-mono rex-text-secondary">
            {@block.flavor || @block.creator_name || "unknown"}
          </code>
        </div>
        <div class="mt-1">Preserved intact on the Rex server.</div>
      </div>
    </div>
    """
  end

  def layout_node(%{node: {:split, split}} = assigns) do
    before_has_focus? = Layout.contains_block?(split.before, assigns.focused_block_id)
    after_has_focus? = Layout.contains_block?(split.after, assigns.focused_block_id)

    assigns =
      assign(assigns,
        split: split,
        vertical?: split.direction == :vertical,
        before_flex: "#{split.ratio} 1 0%",
        after_flex: "#{Float.round(1.0 - split.ratio, 4)} 1 0%",
        before_hidden_mobile?:
          assigns.mobile_focus_only && not before_has_focus? && after_has_focus?,
        after_hidden_mobile?:
          assigns.mobile_focus_only && not after_has_focus? && before_has_focus?
      )

    ~H"""
    <div
      id={"split-#{@split.id}"}
      class={[
        "flex-1 flex min-w-0 min-h-0",
        if(@vertical?, do: "flex-col", else: "flex-row")
      ]}
    >
      <div
        class={[
          "min-w-0 min-h-0",
          if(@before_hidden_mobile?, do: "hidden lg:flex", else: "flex"),
          if(@after_hidden_mobile?, do: "rex-mobile-solo")
        ]}
        style={"flex: #{@before_flex}"}
      >
        <.layout_node
          node={@split.before}
          host_id={@host_id}
          session_id={@session_id}
          focused_block_id={@focused_block_id}
          program_statuses={@program_statuses}
          recent_done_blocks={@recent_done_blocks}
          search_block_id={@search_block_id}
          search_query={@search_query}
          mobile_focus_only={@mobile_focus_only}
          dockable={@dockable}
          dock_in_new_tab={@dock_in_new_tab}
        />
      </div>

      <div
        id={"divider-#{@split.id}"}
        phx-hook="SplitPaneHook"
        data-direction={Atom.to_string(@split.direction)}
        data-first-block-id={@split.first_block_id}
        data-second-block-id={@split.second_block_id}
        role="separator"
        tabindex="0"
        aria-label={if(@vertical?, do: "Resize vertical split", else: "Resize horizontal split")}
        aria-orientation={if(@vertical?, do: "horizontal", else: "vertical")}
        aria-valuemin="10"
        aria-valuemax="90"
        aria-valuenow={round((@split.ratio || 0.5) * 100)}
        class={[
          "rex-split-divider shrink-0 focus:outline-none focus-visible:ring-1 focus-visible:ring-[var(--rex-mint)]",
          if(@mobile_focus_only, do: "hidden lg:block", else: "block"),
          if(@vertical?, do: "h-2 cursor-row-resize", else: "w-2 cursor-col-resize")
        ]}
      />

      <div
        class={[
          "min-w-0 min-h-0",
          if(@after_hidden_mobile?, do: "hidden lg:flex", else: "flex"),
          if(@before_hidden_mobile?, do: "rex-mobile-solo")
        ]}
        style={"flex: #{@after_flex}"}
      >
        <.layout_node
          node={@split.after}
          host_id={@host_id}
          session_id={@session_id}
          focused_block_id={@focused_block_id}
          program_statuses={@program_statuses}
          recent_done_blocks={@recent_done_blocks}
          search_block_id={@search_block_id}
          search_query={@search_query}
          mobile_focus_only={@mobile_focus_only}
          dockable={@dockable}
          dock_in_new_tab={@dock_in_new_tab}
        />
      </div>
    </div>
    """
  end

  attr :state, :atom, required: true
  attr :recent_done?, :boolean, default: false
  attr :test_id, :string, required: true

  def agent_status(assigns) do
    ~H"""
    <span
      :if={@state}
      data-testid={@test_id}
      data-agent-state={@state}
      data-state={to_string(@state)}
      data-recent-done={@state == :done && @recent_done?}
      title={"Agent: #{String.capitalize(to_string(@state))}"}
      class="rex-activity-badge inline-flex shrink-0 items-center gap-1 rounded-full px-1.5 py-0.25 text-[10px] font-medium"
    >
      <.ui_icon
        :if={@state == :working}
        name={:working_spinner}
        class="rex-working-spinner size-2.5 shrink-0"
      />
      <span
        :if={@state != :working}
        class="size-1.5 rounded-full bg-current"
        aria-hidden="true"
      />
      {String.capitalize(to_string(@state))}
    </span>
    """
  end
end
