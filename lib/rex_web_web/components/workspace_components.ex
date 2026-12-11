defmodule RexWebWeb.WorkspaceComponents do
  @moduledoc """
  Functional components for the recursive split-pane terminal workspace.
  """

  use Phoenix.Component

  attr :node, :any, required: true
  attr :host_id, :string, default: "local"
  attr :session_id, :string, required: true
  attr :focused_block_id, :string, default: nil
  attr :program_statuses, :map, default: %{}
  attr :search_block_id, :string, default: nil
  attr :search_query, :string, default: ""
  attr :mobile_focus_only, :boolean, default: false

  def layout_node(%{node: nil} = assigns) do
    ~H"""
    <div class="flex-1 flex items-center justify-center text-xs text-zinc-500">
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
      class={[
        "flex-1 flex-col min-w-0 min-h-0 bg-zinc-950 border transition-colors",
        if(@mobile_focus_only && not @focused?, do: "hidden lg:flex", else: "flex"),
        if(@focused?, do: "border-emerald-500/70", else: "border-zinc-800")
      ]}
    >
      <div class="h-7 shrink-0 bg-zinc-900/90 border-b border-zinc-800 px-2.5 flex items-center justify-between gap-2 text-[11px]">
        <div class="flex items-center gap-2 min-w-0">
          <span class={[
            "inline-block w-1.5 h-1.5 rounded-full shrink-0",
            if(@focused?, do: "bg-emerald-400", else: "bg-zinc-600")
          ]} />
          <span class="font-medium text-zinc-200 truncate" title={@block.id}>
            {@block.label}
          </span>
          <span
            :if={@program_status}
            data-testid={"program-status-#{@block.id}"}
            class={[
              "rounded px-1.5 py-0.25 text-[10px] font-medium shrink-0",
              program_status_class(@program_status.state)
            ]}
            title={@program_status.label || @program_status.state}
          >
            {@program_status.state}
          </span>
          <span
            :if={@block.terminal?}
            id={"pane-permission-#{@block.id}"}
            phx-update="ignore"
            data-pane-ro={@block.id}
            hidden
            class="inline-flex items-center gap-1 rounded bg-amber-900/60 border border-amber-700/60 px-1.5 text-[10px] text-amber-200 shrink-0"
          >
            Read-only
            <button
              type="button"
              phx-click="takeover_block"
              phx-value-block_id={@block.id}
              class="underline hover:text-white"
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
            class="text-zinc-500 truncate"
          >
            Idle
          </span>
          <span
            :if={@block.terminal?}
            id={"pane-notice-#{@block.id}"}
            phx-update="ignore"
            data-pane-notice={@block.id}
            role="status"
            class="text-amber-300 truncate"
          />
          <span
            :if={@block.terminal?}
            id={"pane-history-#{@block.id}"}
            phx-update="ignore"
            data-pane-history={@block.id}
            hidden
            class="text-zinc-400 shrink-0"
          >
            History limit reached
          </span>
          <span
            :if={@block.terminal?}
            id={"pane-size-#{@block.id}"}
            phx-update="ignore"
            data-pane-size={@block.id}
            data-testid={"pane-size-#{@block.id}"}
            class="text-zinc-500 font-mono shrink-0"
          >
            --×--
          </span>
        </div>

        <div class="flex items-center gap-1 shrink-0">
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="toggle_search"
            phx-value-block_id={@block.id}
            title="Search scrollback"
            class="rounded px-1.5 py-0.5 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100"
          >
            ⌕
          </button>
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="zoom_block"
            phx-value-block_id={@block.id}
            title="Toggle zoom"
            class="rounded px-1.5 py-0.5 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100"
          >
            ⤢
          </button>
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="split_block"
            phx-value-block_id={@block.id}
            phx-value-direction="horizontal"
            title="Split Right"
            data-testid={"split-right-#{@block.id}"}
            class="rounded px-1.5 py-0.5 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100"
          >
            ◫
          </button>
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="split_block"
            phx-value-block_id={@block.id}
            phx-value-direction="vertical"
            title="Split Down"
            data-testid={"split-down-#{@block.id}"}
            class="rounded px-1.5 py-0.5 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100"
          >
            ⬓
          </button>
          <button
            :if={@block.terminal?}
            type="button"
            phx-click="resnapshot_block"
            phx-value-block_id={@block.id}
            title="Resnapshot terminal"
            class="rounded px-1.5 py-0.5 text-zinc-400 hover:bg-zinc-800 hover:text-zinc-100"
          >
            ↻
          </button>
          <button
            type="button"
            phx-click="close_block"
            phx-value-block_id={@block.id}
            title="Close pane"
            data-testid={"close-pane-#{@block.id}"}
            class="rounded px-1.5 py-0.5 text-zinc-400 hover:bg-red-900/60 hover:text-red-200"
          >
            ×
          </button>
        </div>
      </div>

      <div
        :if={@block.terminal? && @searching?}
        class="h-8 shrink-0 bg-zinc-900 border-b border-zinc-800 px-2 flex items-center gap-1.5 text-xs"
      >
        <form phx-submit="search_next" class="flex-1 flex items-center gap-1.5">
          <input type="hidden" name="block_id" value={@block.id} />
          <input
            type="text"
            name="query"
            value={@search_query}
            placeholder="Find in terminal…"
            autofocus
            class="flex-1 rounded border border-zinc-700 bg-zinc-950 px-2 py-0.5 text-xs text-zinc-100 focus:border-emerald-500 focus:outline-none"
          />
          <button
            type="submit"
            class="rounded border border-zinc-700 bg-zinc-800 px-2 py-0.5 text-[11px] text-zinc-200 hover:bg-zinc-700"
          >
            Next
          </button>
          <button
            type="button"
            phx-click="search_prev"
            phx-value-block_id={@block.id}
            class="rounded border border-zinc-700 bg-zinc-800 px-2 py-0.5 text-[11px] text-zinc-200 hover:bg-zinc-700"
          >
            Prev
          </button>
          <button
            type="button"
            phx-click="toggle_search"
            phx-value-block_id={@block.id}
            class="rounded px-1.5 py-0.5 text-zinc-400 hover:text-zinc-100"
          >
            ×
          </button>
        </form>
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
        class="rex-terminal-host flex-1 min-w-0 min-h-0 bg-zinc-950 p-1 overflow-hidden"
      >
      </div>

      <div
        :if={!@block.terminal?}
        class="flex-1 flex flex-col items-center justify-center p-6 text-center text-xs text-zinc-400 bg-zinc-950/80"
      >
        <div class="font-medium text-zinc-300 mb-1">Unsupported Rex Block</div>
        <div class="text-zinc-500">
          Flavor:
          <code class="font-mono text-zinc-400">
            {@block.flavor || @block.creator_name || "unknown"}
          </code>
        </div>
        <div class="text-zinc-500 mt-1">Preserved intact on the Rex server.</div>
      </div>
    </div>
    """
  end

  def layout_node(%{node: {:split, split}} = assigns) do
    before_has_focus? = node_contains_block?(split.before, assigns.focused_block_id)
    after_has_focus? = node_contains_block?(split.after, assigns.focused_block_id)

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
          if(@before_hidden_mobile?, do: "hidden lg:flex", else: "flex")
        ]}
        style={"flex: #{@before_flex}"}
      >
        <.layout_node
          node={@split.before}
          host_id={@host_id}
          session_id={@session_id}
          focused_block_id={@focused_block_id}
          program_statuses={@program_statuses}
          search_block_id={@search_block_id}
          search_query={@search_query}
          mobile_focus_only={@mobile_focus_only}
        />
      </div>

      <div
        id={"divider-#{@split.id}"}
        phx-hook="SplitPaneHook"
        data-direction={Atom.to_string(@split.direction)}
        data-first-block-id={@split.first_block_id}
        data-second-block-id={@split.second_block_id}
        role="separator"
        aria-orientation={if(@vertical?, do: "horizontal", else: "vertical")}
        class={[
          "shrink-0 bg-zinc-800 hover:bg-emerald-500/70 transition-colors",
          if(@mobile_focus_only, do: "hidden lg:block", else: "block"),
          if(@vertical?, do: "h-1 cursor-row-resize", else: "w-1 cursor-col-resize")
        ]}
      />

      <div
        class={[
          "min-w-0 min-h-0",
          if(@after_hidden_mobile?, do: "hidden lg:flex", else: "flex")
        ]}
        style={"flex: #{@after_flex}"}
      >
        <.layout_node
          node={@split.after}
          host_id={@host_id}
          session_id={@session_id}
          focused_block_id={@focused_block_id}
          program_statuses={@program_statuses}
          search_block_id={@search_block_id}
          search_query={@search_query}
          mobile_focus_only={@mobile_focus_only}
        />
      </div>
    </div>
    """
  end

  defp node_contains_block?({:leaf, %{id: id}}, target), do: id == target

  defp node_contains_block?({:split, %{before: b, after: a}}, target) do
    node_contains_block?(b, target) or node_contains_block?(a, target)
  end

  defp node_contains_block?(_, _), do: false

  defp program_status_class("working"), do: "bg-sky-900/70 text-sky-200 border border-sky-700/60"

  defp program_status_class("blocked"),
    do: "bg-amber-900/70 text-amber-200 border border-amber-700/60"

  defp program_status_class("done"),
    do: "bg-emerald-900/70 text-emerald-200 border border-emerald-700/60"

  defp program_status_class("error"), do: "bg-red-900/70 text-red-200 border border-red-700/60"
  defp program_status_class(_), do: "bg-zinc-800 text-zinc-300 border border-zinc-700"
end
