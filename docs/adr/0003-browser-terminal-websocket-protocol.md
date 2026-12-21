# ADR 0003: Browser Terminal WebSocket Protocol (`rexweb.terminal.v1`)

**Status:** Accepted (M0, 2026-12-10)

## Context

Terminal output is high-frequency binary data (both `GHOSTSNP` snapshots and live VT escape streams) that must not pass through Phoenix LiveView assigns, DOM patches, or `Phoenix.PubSub`. The browser must never connect directly to Rex's Unix socket or receive Rex tickets/reconnect tokens.

## Decision

Serve a dedicated WebSocket route (`GET /ws/terminal`, subprotocol `rexweb.terminal.v1`) via `WebSockAdapter` + `RexWebWeb.Sockets.TerminalSocket`:

- **Binary frames (Server -> Browser):** `<<type::8, seq::big-unsigned-64, payload::binary>>`
  - `0x01`: `GHOSTSNP` v1 snapshot chunk
  - `0x02`: live VT output bytes
  - `seq` is decoded as JS `BigInt` (zero IEEE-754 precision loss).
- **JSON text frames:** structured control messages (`auth`, `ready`, `snapshot_end`, `resize`, `theme`, `child_exited`, `permission`, `ack`, `input`, `paste`, `gap`, `error`, `closed`, `input_result`, `ping`/`pong`).
- **Browser appearance:** Local theme changes use the existing attachment and snapshot flow to initialize the renderer with the selected colors. Rex theme metadata remains on the wire and the browser applies its own palette.
- **End-to-end backpressure:** `TerminalBridge` maps each upstream `RexEx` `{:data, bytes}` chunk to its last emitted `seq` and calls `RexEx.Terminals.ack_stream/2` only after receiving `{"type":"ack","seq":"..."}` emitted from `ghostty-web`'s `term.write(bytes, callback)`. Exceeding `256 KiB` outstanding live output or the `10s` ack timeout closes the socket explicitly instead of dropping bytes.
- **Recovery and input outcomes:** Each attachment is fenced to its own grant and socket. Recovery uses a fresh snapshot on each bounded retry, including upstream EOF without a confirmed child exit. Writable panes retry fitting at most twice per layout change while Rex retains control of effective size. The browser serializes input, reports a missing reply as ambiguous, and discards queued input on disconnect. The server sends one outcome per input and paste frame.
- **Clipboard:** Copy uses the browser's terminal selection. Native paste events on the terminal send plain text through the dedicated `paste` message so Rex owns bracketed paste.
- Snapshot fragments staged before the end marker can return credit to keep the 16-delivery SDK window moving. Once framed output is outstanding, even metadata-only SDK deliveries wait behind the earlier frame's renderer ACK. The application rejects output overflow before forwarding it.

## Consequences

- Complete separation of control plane (LiveView) and data plane (binary WebSocket).
- Bounded server memory under slow consumers.
- Zero Rex internals or credentials exposed to browser JavaScript.

### Pending terminal operations

Each bridge runs one RPC at a time. At most 64 more operations and twice the maximum paste size in payload bytes may wait. Only adjacent asynchronous resizes coalesce. The five-second budget starts before mailbox delivery. Revoking the writer lease rejects pending operations while an already dispatched operation may still complete. Queue depth, queued bytes, RPC and ACK milliseconds and SSH reconnect counts are available via RexWeb telemetry without payloads or host labels.
