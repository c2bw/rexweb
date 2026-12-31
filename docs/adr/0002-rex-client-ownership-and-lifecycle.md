# ADR 0002: RexEx Client Ownership and Terminal Lifecycle

**Status:** Accepted (M0, 2026-12-10)

## Context

In `rex_ex` 0.1.0, `RexEx.Terminals.subscribe_stream/3` shares one Rex data connection per `{client, target}`. A second subscriber on the same `RexEx` client receives `starts_at: :live` rather than a fresh `GHOSTSNP` snapshot. Additionally, Rex tracks size ownership and focus per Rex client connection.

## Decision

1. **Control plane (`WorkspaceLive`):** Each LiveView has a `WorkspaceController` with a dedicated Rex control client for discovering sessions, applying workspace mutations, and observing events. The controller monitors its owning LiveView and stops the client when it exits. For a custom script launch, the controller creates a terminal via `RexWeb.RexBackend` with a direct harness command. The assembled initial prompt and saved startup options are process arguments.
2. **Data plane (`RexWeb.TerminalBridge`):** Each authenticated browser terminal WebSocket spawns a dedicated, temporary-restart `TerminalBridge` under `RexWeb.TerminalSupervisor`, which starts its own dedicated `RexEx` client.
   - Guarantees every attach and browser reload receives `starts_at: :beginning` with a fresh, authoritative `GHOSTSNP` snapshot.
   - Isolates per-attachment size requests and focus semantics.
   - Monitors the WebSocket process so abrupt browser tab close or crash immediately unsubscribes and stops the dedicated `RexEx` client.
3. **Borrowed-session invariant:** Closing the browser, logging out, or restarting Phoenix NEVER calls `RexEx.Sessions.destroy/2` on borrowed sessions; Rex sessions persist on the Rex server.

## Consequences

- Clean resource teardown verified on disconnect/reload.
- Global socket count is bounded by `max_terminal_sockets` (default 32) to cap per-bridge `RexEx` client connections.
- Reconnect defaults to fresh resnapshot (new generation token) rather than experimental byte-offset resume.

M7 adds bounded reconnect with a fresh terminal attachment and a fresh control client after a workspace event gap. The browser retains the selected session in per-tab session storage and Rex supplies the active window and focused pane on attachment. A missing session falls back to an available session with a visible notice. [browser and isolated Rex test guide](../../e2e/README.md)

The sessions sidebar uses the connected Rex host's session order. A reorder is a control-plane mutation through `RexEx.Sessions.move/3`, followed by a fresh session list. The workspace keeps its current session attachment during the move.

Rex assigns block ownership to the client that creates or reopens a block, and only the owner sets the PTY size. `RexWeb.RexBackend.SDK` releases that ownership with `RexEx.Blocks.release/2` after each split, new tab and undo-close, because terminals are sized by their own dedicated clients. RexWeb releases instead of having terminals take ownership, so it never overrides another Rex client that owns the block.

Floating layers are repositioned through the control plane with `RexEx.Layers.resize/4`. Docking uses `RexEx.Blocks.move/4` beside a tiled pane and preserves the original block and its process. When the current tab has an empty tiled layout, RexWeb creates a tab with a shell to provide the required tiled anchor.
