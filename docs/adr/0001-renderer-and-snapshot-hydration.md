# ADR 0001: Terminal Renderer and Ghostty Snapshot Hydration

**Status:** Superseded in part by [ADR 0006](0006-ghostty-web-renderer.md) (renderer moved from `@xterm/xterm` to `ghostty-web@0.4.0`; `ghostty-vt-small.wasm` snapshot hydration decision remains active)

## Context

Rex 1.0.1 (API revision 31) starts every fresh terminal data stream (`rex.data.terminal.v1`) with a binary Ghostty snapshot (`GHOSTSNP` v1) followed by live VT bytes interleaved with nonce-tagged APC control messages. RexWeb must hydrate existing terminals—including already-running fullscreen alternate-screen TUIs—losslessly in modern desktop browsers without inventing protocol behavior or silently dropping bytes.

## Candidates Evaluated

1. **`ghostty-web@0.4.0` (Coder)**
   - Inspected npm package and compiled `ghostty-vt.wasm` (`423 KiB`, 63 exports).
   - **Finding:** Does **not** export `ghostty_snapshot_decoder_*` or `ghostty_formatter_*`. Cannot ingest Rex's `GHOSTSNP` v1 format natively.
2. **`@wterm/ghostty@0.6.1` (Vercel Labs)**
   - Inspected npm package and compiled `ghostty-vt.wasm` (`600 KiB`, 69 exports).
   - **Finding:** Also does **not** export `ghostty_snapshot_decoder_*` or `ghostty_formatter_*`.
3. **`@xterm/xterm@6.0.0` + pinned official `libghostty-vt` WASM snapshot adapter (`ghostty-vt-small.wasm`)**
   - Inspected official `ghostty-org/ghostty` `tip` release artifact `ghostty-vt-small.wasm` (`855 KiB`, MIT license, 219 exports, zero host WASM imports required).
   - **Finding:** Exports the full official C ABI for `ghostty_snapshot_decoder_new_buf`, `ghostty_snapshot_decoder_decode`, `ghostty_terminal_get`, and `ghostty_formatter_terminal_new` / `ghostty_formatter_format_alloc`.
   - Verified against real Rex 1.0.1 `GHOSTSNP` v1 captures (shell + `htop` + Vim 9.1): decodes to the exact byte boundary and formats with `GHOSTTY_FORMATTER_FORMAT_VT`, `TRIM=false`, `EXTRAS=GHOSTTY_FORMATTER_EXTRAS_ALL` to reproduce palette, modes (including `?1049h` alternate screen, `?25l`, `?1h`, `?1000h`/`?1006h`), tabstops, cell contents, colors, and cursor position.
   - `@xterm/xterm@6.0.0` provides mature Chrome/Firefox rendering, native `term.write(data, callback)` for exact end-to-end backpressure, IME/Unicode/SGR mouse/bracketed paste, selection/clipboard, and `@xterm/addon-fit`.

## Decision

Adopt **`@xterm/xterm@6.0.0`** (with `@xterm/addon-fit`) as the browser terminal renderer, paired with the pinned local **`ghostty-vt-small.wasm`** (`priv/static/wasm/ghostty-vt-small.wasm`, SHA-256 verified, zero CDN dependencies) as a narrow browser-side `GHOSTSNP` v1 -> VT hydration adapter. Suppress `xterm.js` `onData` during snapshot hydration to prevent duplicate emulator replies.

## Consequences

- Primary shell and alternate-screen reattachment are covered by the [browser and isolated Rex test guide](../../e2e/README.md). Full scrollback, every terminal mode, and primary-screen restoration require broader coverage.
- The [WASM provenance record](../ghostty-wasm.md) pins the source revision, artifact digest and license notices. The browser verifies the same hash before instantiating the decoder.
- Self-hosted asset bundle with strict CSP (`script-src 'self' 'wasm-unsafe-eval'`).
- Re-evaluating a direct `libghostty-vt` browser renderer remains possible in future versions without changing the server or `rexweb.terminal.v1` wire protocol, because the server transmits raw `GHOSTSNP` bytes on `0x01` frames.

M7 uses the pinned formatter's buffer-size query before allocating up to 32 MiB of VT output. The live suite confirmed active-screen and cursor hydration and identified missing prior primary-screen contents after attaching during Vim. [browser and isolated Rex test guide](../../e2e/README.md)
