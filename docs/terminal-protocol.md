# RexWeb Terminal Protocol

**Verified against:**
- Rex server: `1.0.1` (`commit: fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0`, `built: 2026-12-03T16:21:45Z`, `platform: linux_amd64`)
- Negotiated Rex API revision: `31` (server range `0..31`)
- Published Elixir SDK: `rex_ex` `0.1.2` (from Hex.pm)
- Browser renderer: `ghostty-web` `0.4.0` with a [locally built, SHA-256-pinned WASM module](ghostty-wasm.md#browser-renderer)
- Snapshot decoder: official upstream `ghostty-org/ghostty` `ghostty-vt-small.wasm` (`855 KiB`, MIT, SHA-256 `058b8abc648d43e01bcdbc6e97d26bf11b5b32ea30400d72527eede6ded95732`)
- Browser tested: Google Chrome `158.0.8127.36` (Linux x86_64)

## 1. Upstream Rex 1.0.1 Data Stream (`rex.data.terminal.v1`)

Verified from the live Rex 1.0.1 server's `/llms.txt` documentation and live binary stream captures via `RexEx.Terminals.subscribe_stream/3`:

1. **Subscription lifecycle (via `rex_ex` 0.1.2 public API):**
   - `RexEx.Terminals.subscribe_stream(client, target, credit: 16)` returns `{:ok, {owner, ref}}`.
   - First message for a fresh attachment:
     `{:rex_ex, ref, {:ready, %{channel_nonce: uint64, starts_at: :beginning}}}`
   - Late subscribers on an already-open client stream receive `starts_at: :live` (no snapshot). RexWeb avoids late joins by owning a dedicated `RexEx` client per terminal attachment.
   - Subsequent messages: `{:rex_ex, ref, {:data, binary}}` (1 to 65,536 bytes; chunk boundaries carry no framing meaning).
   - Flow control: `RexEx.Terminals.ack_stream(subscription, count)` releases credit back to RexEx.
   - Cleanup: `RexEx.Terminals.unsubscribe_stream(subscription)` and stopping the dedicated `RexEx` client closes the data stream without destroying the Rex session.

2. **Initial Snapshot Format (`GHOSTSNP` v1):**
   - A fresh stream begins immediately with a self-delimiting Ghostty binary snapshot:
     - 8-byte ASCII magic: `"GHOSTSNP"` (`<<71, 72, 79, 83, 84, 83, 78, 80>>`)
     - 2-byte unsigned little-endian version: `1`
     - Sequence of framed records:
       - `u16 LE` record type (`1=TERMINAL`, `2=SCREEN`, `3=PAGE`, `4=HISTORY`, `5=READY`, `6=FINISH`, `7=CONTINUATION`)
       - `u32 LE` payload length
       - `u32 LE` CRC-32C checksum
       - `payload[len]` bytes
     - Terminated deterministically by record type `6` (`FINISH`, `len=0`).
   - Because `GHOSTSNP` v1 is self-delimiting, `RexWeb.TerminalStreamParser` locates the exact snapshot boundary by parsing record headers rather than scanning binary bytes for escape sequences.
   - Snapshots exceeding the configured limit (`8 MiB` default) are rejected explicitly with `:snapshot_too_large` before unbounded buffering.

3. **In-Band Rex Control Messages (APC):**
   - Immediately after the `FINISH` record, live terminal bytes follow, interleaved with nonce-authenticated APC sequences:
     `ESC _ rex1;<decimal_nonce>;<json> ESC \`
   - `<decimal_nonce>` is the 64-bit unsigned `channel_nonce` formatted in decimal (can exceed `2^53 - 1`, so it is compared strictly as an exact integer/decimal string).
   - Verified message types in revision 31:
     - `resize`: `{"type":"resize","cols":N,"rows":M,"cell_width_px":W,"cell_height_px":H,"owner":string|null}` — one arrives immediately after `FINISH`, and another on every effective size change.
     - `theme`: `{"type":"theme","foreground":...,"background":...,"cursor":...,"palette":[...],"scheme":"light"|"dark"}`
     - `child_exited`: `{"type":"child_exited","exit_code":N}`
   - Security: APC sequences whose nonce does not match `channel_nonce` (e.g., printed by a program inside the PTY) are skipped and never applied. Ordinary non-Rex APC, OSC, and CSI sequences are preserved byte-for-byte.

## 2. Browser application protocol (`rexweb.terminal.v1`)

Dedicated WebSocket endpoint: `GET /ws/terminal` (subprotocol `rexweb.terminal.v1`).
Upgrade requires valid `Host`, exact `Origin` match, and an authenticated, non-revoked session cookie.

Custom script launches are workspace control operations. RexWeb joins the saved prompt and any run-specific messages into one initial prompt and starts the operator's saved harness command with its CLI arguments. The prompt replaces the optional `{prompt}` marker after parsing the flags or is passed as a positional argument. Terminal traffic for that process uses the dedicated WebSocket described here.

### Pre-Auth Phase (5s timeout)
- Browser MUST send JSON text frame: `{"type":"auth","grant":"<single-use-grant>"}`.
- Server atomically redeems the grant scoped to `{session_token, host_id, host_revision, rex_session_id, block_id, writable, takeover, generation}`. No terminal bytes are streamed before acceptance.

### Server -> Browser Frames
- **Binary frames** (`9-byte header + payload`):
  - Byte `0`: `0x01` = `GHOSTSNP` snapshot chunk, `0x02` = live VT output bytes
  - Bytes `1..8`: unsigned 64-bit big-endian sequence number (`seq`, decoded as JS `BigInt`)
  - Bytes `9..N`: payload bytes
- **JSON text frames**:
  - `ready`: `{type, protocol, generation, writable, cols, rows, cell_width_px, cell_height_px}`
  - `snapshot_end`: `{type, seq: "<decimal>", total_bytes}`
  - `resize`: `{type, cols, rows, cell_width_px, cell_height_px, owner}`
  - `theme`: `{type, foreground, background, cursor, palette, scheme}`
  - `child_exited`: `{type, exit_code}`
  - `permission`: `{type,writable}`, sent when another web attachment takes the writer lease
  - `gap` / `error` / `closed`
  - `input_result`: `{type,ok,error?}`, one FIFO result per input or paste frame. Success means Rex accepted the request. An ambiguous SDK result or a lost reply is surfaced without replay.

### Browser -> Server Frames (JSON text only)
- `ack`: `{"type":"ack","seq":"<decimal>"}` — sent **only** after `ghostty-web`'s `term.write(bytes, callback)` ingests the bytes into WASM and the frame-paced completion callback runs (via `requestAnimationFrame` when visible, with a timer fallback when hidden or occluded so background tabs do not stall ACKs).
- `input`: `{"type":"input","data":"<valid UTF-8>"}` -> `RexEx.Terminals.write/3`
- `paste`: `{"type":"paste","text":"<valid UTF-8>"}` -> `RexEx.Terminals.paste/3`
- `resize`: `{"type":"resize","cols":N,"rows":M,"cell_width_px":W?,"cell_height_px":H?}` (validated 20..300 x 5..120, optional pixel metrics 1..256, 150ms debounced) -> `RexEx.Terminals.request_size/5`
- `ping`: `{"type":"ping"}` -> `{"type":"pong"}` (additionally, the server sends RFC 6455 WebSocket `Ping` control frames every 25 s so hidden/throttled browser tabs stay alive past the 60 s idle timeout)

A full bridge queue rejects work with `queue_full`. Requests that expire before dispatch return `queue_timeout`. Lease changes reject pending operations with `read_only`. An interrupted active write can have an unknown outcome and must not be automatically replayed.

## 3. Initial Hydration & End-to-End Backpressure

1. `TerminalBridge` stages and verifies the `GHOSTSNP` boundary, sends `0x01` binary chunks + `snapshot_end`.
2. Browser concatenates the staged snapshot (capped at `8 MiB`), decodes it in `ghostty-vt-small.wasm` via `ghostty_snapshot_decoder_new_buf` + `ghostty_snapshot_decoder_decode`, and formats it via `ghostty_formatter_terminal_new` (`GHOSTTY_FORMATTER_FORMAT_VT`, `TRIM=false`, `EXTRAS=GHOSTTY_FORMATTER_EXTRAS_ALL`).
3. The formatter queries its output size before allocating, caps VT hydration at 32 MiB, and formats the active screen. This emits the 256-color palette (`OSC 4`), active modes (including `?1049h` alternate screen, `?25l` cursor visibility, `?1h` application cursor keys, `?1000h`/`?1006h` SGR mouse), tabstops, scrolling region, full cell grid, and cursor position.
4. `TerminalHook` permanently replaces `ghostty-web`'s `processTerminalResponses` to drain `wasmTerm.readResponse()` across both snapshot hydration and live streaming, so emulator query replies are never echoed back to Rex.
5. The bridge can release credit for snapshot fragments it has staged in its bounded parser before `FINISH`. This lets snapshots span the 16-delivery RexEx window. After frames are emitted, each SDK delivery is recorded in FIFO order through its final WebSocket sequence. Metadata-only deliveries behind outstanding frames wait for the same renderer ACK. Duplicate and future ACKs grant no credit. The oldest outstanding delivery has a 10 s deadline. Snapshot assembly has a 15 s deadline.
6. The bridge rejects a delivery that would exceed 256 KiB of outstanding live output before forwarding it. At EOF it drains frames already sent and explicitly reports incomplete framing. The browser validates contiguous binary sequences and the exact snapshot byte total, and queues output with resize and exit metadata in wire order while ghostty-web consumes writes.

7. Recovery requests a fresh grant and snapshot. Each browser attempt owns its timers, callbacks, ACKs and input queue. After a temporary failure the browser retries with jitter and a six-attempt budget. A heartbeat runs every 20 s in an attached pane and waits 10 s for a reply. An upstream EOF without a child exit uses the same retry budget. If a tab was frozen or throttled in the background and exhausted retries, returning to the visible tab (`visibilitychange`) automatically resnapshots the pane (and wakes pending backoff retries immediately). Explicit logout, invalid authorization, incompatible snapshots and confirmed child exits require an operator action before another attempt. The resnapshot control is available on each pane.
8. The browser serializes input RPCs and keeps at most 64 queued entries and 256 KiB of queued and in-flight UTF-8 data. Adjacent queued text can share a write. Paste remains a separate request. It discards unsent entries and reports a dispatched request with no result as ambiguous on interruption, and never replays input. Input attempted during attachment or without the writer lease gets a notice specific to that state. Transient notices clear when the pane is ready or the lease is regained. A late success for an in-flight write preserves the warning about input discarded on lease loss. An ambiguous write notice stays visible through reattachment until Rex accepts new input. Web writer leases are checked at the socket on each input, paste and resize. Rex owns effective PTY size independently of browser leases. Rex applies a size request only from the block owner, or from any client if the block has no owner, and creating or reopening a block makes the calling client its owner. The workspace client therefore releases each block it creates or reopens, so that the terminal client can size it. A writable pane remeasures after late size metadata, missing measurements or an unanswered resize, with up to two retries (750 ms then 1500 ms) per fit cycle.

Clipboard copies are browser-local. Dragging over terminal text copies the selection on release. Right-clicking with a selection copies it again. A click that only focuses the pane leaves the clipboard alone. With no selection, `Ctrl+C` reaches the PTY and right-click opens the browser's context menu. The browser sends plain clipboard text in a single `paste` request so Rex handles bracketed paste.

Mouse wheel input is intercepted via `ghostty-web`'s custom wheel handler before its alternate-screen fallback. When mouse tracking (`?1000h`, `?1002h`, or `?1003h`) is enabled, wheel gestures emit SGR (`?1006h`) or X10 mouse wheel events (`64`/`65` vertical, `66`/`67` horizontal) rather than synthesizing Up/Down arrow keys; holding `Shift` on the primary screen bypasses mouse tracking to scroll local scrollback. On the alternate screen without mouse tracking, wheel input honors DEC mode `1007` (Alternate Scroll) and DECCKM (`?1h`).

Scrollback search runs in the browser. It maps case-insensitive matches back to the original terminal cells and preserves the original text when copying a match.

RexWeb uses the browser's saved appearance for the canvas and WASM terminal colors. The wire `theme` message carries Rex's theme metadata. Each pane has its own WASM renderer instance, created from the shared integrity-checked module. Changing the browser theme on a live pane waits for pending input acknowledgments and reattaches for a fresh snapshot because ghostty-web 0.4.0 sets its WASM colors at creation. The Rex session keeps running while the browser rebuilds the terminal from that snapshot. Scrollback cached only in the browser is cleared.

## 4. Redacted Fixture Inventory & Actual M0 Verification Results

All live captures were collected from an isolated temporary Rex 1.0.1 server (`--restore=false --config /dev/null`) with synthetic prompts/commands only; no user shell history, credentials, or tokens were logged or committed.

| Check | Target / Environment | Result |
| --- | --- | --- |
| Live `GHOSTSNP` v1 shell capture | Rex 1.0.1 / rev 31 (`1349 B` snapshot + `118 B` resize APC) | Decoded cleanly to `80x24`, primary screen, exact cursor & colors |
| Live `GHOSTSNP` v1 `htop` capture | Rex 1.0.1 / rev 31 (`12459 B` snapshot + `119 B` resize APC) | Decoded cleanly to `100x30`, `activeScreen=1`, `?1049h` + `?1000h` + `?1006h` + `?25l` |
| ExUnit suite (`mix test`) | Elixir 1.20.2 / OTP 29 | 18/18 passed (parser fragmentation, 64-bit nonce spoofing, auth/grants, backpressure, security plugs) |
| Node JS unit suite (`npm --prefix assets run test`) | Node v22.23.2 | 5/5 passed (64-bit BigInt frames + live `ghostty-vt-small.wasm` encode/decode round-trip) |
| Real Chrome E2E (`m0_verify.mjs`) | Chrome `158.0.8127.36` + Rex `1.0.1` + Phoenix `1.8.18` | Passed: auth redirect, login, initial `GHOSTSNP` hydration (ASCII/ANSI/Unicode), live keyboard input, viewport resize (`120x45 -> 89x33`), reload attach to already-running `htop` & Vim `9.1` in alternate screen, clean exit to primary shell, 0 console/CSP errors, borrowed Rex session preserved |

## M6 reproducible checks

The [browser and isolated Rex test guide](../e2e/README.md) documents the checked-in browser and server tests. The [WASM provenance record](ghostty-wasm.md) identifies the exact Ghostty artifact and hash gates.

## M7 recovery and fidelity evidence

The browser suite includes restart, input, renderer, and capacity checks. Browser retention defaults to 5,000 scrollback lines and can be set with `REXWEB_SCROLLBACK_LINES`. The indicator marks when the browser's history limit is reached. The pinned Ghostty formatter formats the active screen, so prior contents of an inactive screen are outside the verified restore contract. [Pinned formatter API](https://github.com/ghostty-org/ghostty/blob/90c60853de95b1131cb560f443e429b22950bf1f/include/ghostty/vt/formatter.h)

Floating pane movement and docking use LiveView control events. A position update sends normalized coordinates on drag release or a keyboard move. Docking moves the existing Rex block, and any renderer attachment follows the existing terminal grant and snapshot flow.
