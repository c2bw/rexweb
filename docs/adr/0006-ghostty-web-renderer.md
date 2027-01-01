# ADR 0006: Browser Terminal Renderer on `ghostty-web` (`v0.1.0`)

## Status
Accepted (RexWeb `v0.1.0`)

## Context
Earlier RexWeb prototypes rendered live terminal streams with `@xterm/xterm 6.0.0` (a hand-coded JavaScript VT100 emulator) paired with a pinned `libghostty-vt` WASM decoder (`priv/static/wasm/ghostty-vt-small.wasm`) that converts Rex `GHOSTSNP` v1 snapshots into VT sequences.

Moving to `ghostty-web` (`0.4.0`, MIT) brings Ghostty's actual `libghostty-vt` VT parser and state machine into the browser renderer via WebAssembly with an xterm-compatible API (`Terminal`, `FitAddon`, `write(data, callback)`, `onData`, `buffer.active`).

## Decision
1. **Replace `@xterm/xterm`, `@xterm/addon-fit`, and `@xterm/addon-search` with `ghostty-web@0.4.0`** and a local, zero-dependency `BufferSearch` helper (`assets/js/terminal/buffer_search.js`).
   - Case-insensitive search maps lowercase match offsets back to the original text before selecting terminal cells. This handles characters such as `İ`, whose lowercase form spans two code points.
2. **Self-host and SHA-256-verify the `ghostty-web` WASM module** at `priv/static/wasm/ghostty-web-vt.wasm` via `assets/js/terminal/ghostty_web_loader.js`:
   - Avoids `ghostty-web`'s default `fetch("data:application/wasm;base64,...")` fallback, preserving RexWeb's strict CSP (`connect-src 'self' <allowed ws/wss origins>`, `script-src 'self' 'wasm-unsafe-eval'`).
   - Refuses instantiation if the WASM SHA-256 digest does not match the pinned hash.
3. **Preserve authoritative Rex PTY query ownership:** Override `term.processTerminalResponses` to drain `wasmTerm.readResponse()` without emitting duplicate DA1/DSR/OSC query replies into `onData`, keeping Rex's server-side `libghostty-vt` as the single authoritative responder.
4. **Preserve end-to-end backpressure:** Keep `RexEx.Terminals.ack_stream/2` driven strictly by post-`term.write(bytes, callback)` WASM VT ingestion callbacks (frame-paced via `requestAnimationFrame` when visible, with a timer fallback when hidden or occluded so background tabs do not stall ACKs).
5. **Retain `priv/static/wasm/ghostty-vt-small.wasm` for `GHOSTSNP` v1 snapshot decoding** until upstream `ghostty-web` exposes native `GHOSTSNP` binary snapshot loading directly into a live `GhosttyTerminal` instance.
6. **Backport upstream page-buffer initialization to the browser WASM build.** Zero reused page buffers before initializing them so stale cells cannot reappear when a column resize reflows styled text. The JavaScript package and WASM interface stay at `ghostty-web` 0.4.0. [Build provenance](../ghostty-wasm.md#browser-renderer)
7. **Backport upstream cursor reflow to the browser WASM build.** Reset the destination column for a new row and never clamp the cursor, so that a column resize keeps it behind its text. [Build provenance](../ghostty-wasm.md#browser-renderer)

## Consequences
- **Benefits:** Native Ghostty VT parsing, grapheme cluster handling, SGR stack fidelity (`XTPUSHSGR`/`XTPOPSGR`), and predictable WASM throughput; removes `@xterm/*` dependencies.
- **Unchanged invariants:** Dedicated binary WebSocket `/ws/terminal`, `phx-update="ignore"`, `onData` suppression during hydration, borrowed-session ownership, and strict CSP remain intact.
- **Known remaining limit:** Because `ghostty-web@0.4.0` still receives formatted VT bytes from `ghostty-vt-small.wasm` on fresh `GHOSTSNP` hydration, restoring the inactive primary buffer after a fresh mid-TUI reattachment remains an upstream `libghostty-vt` / `ghostty-web` enhancement.

The browser bundle injects a frame scheduler that recognizes marked write callbacks by identity. Ghostty 0.4.0 schedules the callback directly after ingestion. Only then can the background timer start. Ordinary animation frames use the browser scheduler unchanged. Recheck callback identity and hidden-tab recovery when upgrading Ghostty.
