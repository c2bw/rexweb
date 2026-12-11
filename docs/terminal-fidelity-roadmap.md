# Terminal Fidelity Roadmap: Native `GHOSTSNP` Import into `ghostty-web`

**Status:** Investigation & Roadmap (post-`v0.1.0`)
**Scope:** Eliminating the dual-WASM snapshot adapter and closing the remaining fresh mid-TUI primary-screen restoration gap.

## 1. Current Architecture (`v0.1.0`)

Rex `1.0.1` emits a deterministic `GHOSTSNP` v1 binary snapshot (`GHOSTSNP ... FINISH`) at the start of every `starts_at: :beginning` terminal stream, followed by live VT bytes and nonce-authenticated `ESC _ rex1;<nonce>;<json> ESC \` control frames.

Because `ghostty-web 0.4.0` (`priv/static/wasm/ghostty-web-vt.wasm`, `423 KiB`) does not expose a `GHOSTSNP` binary import entry point in its WASM C-ABI wrapper, RexWeb currently runs a **two-WASM hydration pipeline** inside `TerminalHook`:

1. **`ghostty-vt-small.wasm` (`855 KiB`, `libghostty-vt 1.1.1-dev+90c6085`):** Imports the raw `GHOSTSNP` v1 binary blob into a transient `libghostty-vt` terminal instance and formats the **active screen** into a VT escape sequence stream.
2. **`ghostty-web-vt.wasm` (`423 KiB`, `ghostty-web 0.4.0`):** Consumes the formatted VT bytes via `term.write(...)` with `onData` suppressed and `wasmTerm.readResponse()` drained so Rex remains the sole PTY query responder.

### Concrete Limitations of the Current Adapter

1. **Missing inactive primary-screen history on fresh mid-TUI attach:** When a browser opens a fresh attachment while Vim, `htop`, or another alternate-screen TUI is active, `libghostty-vt`'s VT formatter emits only the active alternate screen and cursor. When the operator later exits the TUI (`CSI ? 1049 l`), the prior primary-screen scrollback is blank (keeping an existing attachment open preserves it).
2. **Duplicate WASM footprint & double parse cost:** The browser downloads, SRI-verifies, and instantiates two separate `libghostty-vt` WASM binaries (`423 KiB + 855 KiB = 1.28 MiB`) and pays a deserialize → VT-format → VT-parse round-trip on every attach/reconnect.
3. **Formatter-level fidelity loss:** Any internal `libghostty-vt` state carried in `GHOSTSNP` v1 that has no lossless VT representation (such as inactive screen scrollback, hyperlink IDs, kitty graphics metadata, or exact mode stack state) is lost during the VT intermediate step.

## 2. What Native `GHOSTSNP` Import Requires

`ghostty-web` already embeds `libghostty-vt` in its own `ghostty-web-vt.wasm` module (`assets/js/terminal/ghostty_web_loader.js`). Loading `GHOSTSNP` v1 directly into `ghostty-web`'s live terminal instance requires upstream (or fork-maintained) exports in `ghostty-web`:

| Layer | Required Capability | Why It Matters |
| --- | --- | --- |
| `libghostty-vt` WASM build | Export `ghostty_terminal_import_snapshot(term, ptr, len)` (or equivalent `GHOSTSNP` v1 decoder) using the same `GHOSTSNP` v1 wire format as Rex `1.0.1` | Directly populates both primary and alternate screens, scrollback pages, cursor state, and terminal modes without VT round-tripping |
| `ghostty-web` JS API | Expose `term.importSnapshot(bytes: Uint8Array): Promise<void>` (or synchronous WASM call + dirty-row repaint + callback) | Allows `TerminalHook` to hydrate atomically between `snapshot_start` / `snapshot_end` and still drive renderer-completion ACKs (`{"type":"ack","seq":"..."}`) |
| Memory & page safety | Bounded WASM heap growth and explicit error return (never trap/OOM silently) when importing large scrollbacks | Preserves RexWeb's bounded-queue, fail-closed recovery contract |
| Query suppression | Ensure `importSnapshot` does not enqueue PTY responses (`DA1`, `DSR`, `OSC 10/11`), or drain `wasmTerm.readResponse()` immediately afterward | Preserves Rex as the single authoritative PTY query responder |
| Dirty-state / viewport sync | Mark all rows dirty, sync `isAlternateBuffer()`, cursor position, and scrollback viewport after import | Prevents stale canvas frames or desynchronized `BufferSearch` / `getViewportY()` offsets |

## 3. Candidate Delivery Paths

1. **Path A — Upstream `ghostty-web` release (preferred):** Track or contribute `GHOSTSNP` v1 import support in upstream `ghostty-web` once `libghostty-vt` stabilizes its public snapshot C-ABI. Zero custom Zig/WASM maintenance burden for RexWeb.
2. **Path B — Pinned single-WASM `ghostty-web` build:** If upstream `ghostty-web` does not expose snapshot import on the required timeline, build a single reproducible MIT-licensed `ghostty-web-vt.wasm` from pinned upstream sources with the `GHOSTSNP` v1 import export enabled, verified by `scripts/ghostty-wasm.mjs` (SHA-256 + SRI). Do **not** fork `ghostty-web` renderer logic unnecessarily—keep the diff limited to the WASM export and thin JS wrapper.

## 4. Verification Gates Before Switching

Before retiring `priv/static/wasm/ghostty-vt-small.wasm`, all of the following gates must pass:

1. **Primary + alternate screen restoration test (live Rex `1.0.1`):**
   - Print a unique marker in a live bash shell (`PRIMARY_BEFORE_VIM`).
   - Open `vim` (entering alternate screen).
   - Open a **brand-new** browser page / fresh attachment mid-Vim and verify Vim's alternate screen and cursor restore accurately.
   - Exit `vim` (`:q!`) and verify `PRIMARY_BEFORE_VIM` is visible on the restored primary screen!
2. **Zero PTY query leakage:** Verify `wasmTerm.readResponse()` stays empty (and no `DA1`/`DSR`/`OSC` replies leak into bash) across fresh snapshot import and reconnects.
3. **SRI & plain-HTTP LAN verification:** Verify the single self-hosted WASM binary loads via native SRI on localhost, HTTPS, and plain-HTTP non-localhost origins (`window.isSecureContext === false`), and that tampered bytes fail closed.
4. **100-reattachment benchmark (`REXWEB_E2E_BENCHMARK=1`):** Verify WASM heap stability (no linear memory leak across 100 snapshot imports) and improved attach latency vs the two-WASM baseline.
5. **Backpressure & protocol tests:** Verify `TerminalStreamParser` deterministic `GHOSTSNP` v1 `FINISH` framing, `snapshot_end` byte-count mismatch rejection, and renderer-driven `ack_stream` credit release remain unchanged.
