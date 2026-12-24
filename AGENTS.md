# AGENTS.md — RexWeb Engineering Guide

RexWeb is an independent, self-hosted Phoenix LiveView browser client for Rex, powered by the published Elixir SDK `rex_ex` (`~> 0.1.3`).

## Non-Negotiable Architecture & Protocol Rules

- **Public RexEx boundary only:** Call only documented public `RexEx` modules (`RexEx`, `RexEx.Server`, `RexEx.Sessions`, `RexEx.Windows`, `RexEx.Blocks`, `RexEx.Layout`, `RexEx.Layers`, `RexEx.Target`, `RexEx.Terminals`, `RexEx.Events`, `RexEx.Event`, `RexEx.ProgramStatus`, `RexEx.Clients`, `RexEx.Endpoint`, `RexEx.Files`, `RexEx.Forwards`). Never call private modules (`RexEx.Control`, `RexEx.Connection`, `RexEx.Protocol`, `RexEx.TerminalStream`) or bypass `RexWeb.RexBackend`.
- **Separate control plane from data plane:** LiveView handles low-frequency workspace/session control. High-frequency terminal bytes travel exclusively over the dedicated binary WebSocket `/ws/terminal` (`rexweb.terminal.v1`) into a `phx-update="ignore"` DOM container. Never put terminal bytes in LiveView assigns, JSON/base64, or `Phoenix.PubSub`.
- **Exact snapshot & APC framing:** Use `RexWeb.TerminalStreamParser` to locate the deterministic `GHOSTSNP` v1 `FINISH` boundary and separate nonce-authenticated `ESC _ rex1;<nonce>;<json> ESC \` control messages. Never assume a WebSocket frame equals a snapshot or complete APC sequence, never drop bytes silently, and preserve 64-bit unsigned nonces/sequences without IEEE-754 precision loss.
- **End-to-end backpressure:** Release `RexEx.Terminals.ack_stream/2` credit only after the browser renderer (`ghostty-web`) invokes its write completion callback and sends `{"type":"ack","seq":"..."}`. Enforce bounded buffers and ack timeouts; close explicitly on overflow instead of silently discarding bytes.
- **Borrowed-session ownership:** Browser close, logout, or Phoenix restart must clean up `TerminalBridge` and its dedicated `RexEx` client, and must NEVER destroy borrowed Rex sessions.
- **Renderer & WASM:** Use `ghostty-web` (`0.4.0`, MIT) with SHA-256-verified self-hosted `priv/static/wasm/ghostty-web-vt.wasm` paired with the pinned local `priv/static/wasm/ghostty-vt-small.wasm` (`libghostty-vt` MIT) snapshot-to-VT adapter. Suppress `onData` during snapshot hydration and drain `wasmTerm.readResponse()` so Rex remains the single authoritative PTY query responder. No external CDN dependencies.

## Security Rules (Mandatory Even on Loopback)

- Default HTTP bind is `127.0.0.1` only. Validate `Host` and exact `Origin` (no wildcards, no `check_origin: false`).
- Single-operator authentication is mandatory (PBKDF2-SHA256 via `RexWeb.Auth`, rate-limited login, session renewal, `HttpOnly`/`SameSite=Strict` cookie, CSRF protection, immediate socket revocation on logout). Never ship default passwords or secrets.
- Terminal WebSockets require authenticated session cookie + exact `Origin` on upgrade + atomic single-use grant in the first JSON `auth` frame (never query-string secrets).
- Never expose raw Rex APIs, sockets, tickets, or reconnect tokens to the browser. Never log passwords, tokens, paste payloads, or terminal output.
- Maintain strict CSP (`script-src 'self' 'wasm-unsafe-eval'`, no `'unsafe-inline'`, no `'unsafe-eval'`). Never write inline `<script>` tags in HEEx templates.

## Phoenix v1.8 & Elixir Guidelines

- Run `mix precommit` (`mix compile --warning-as-errors`, `mix deps.unlock --unused`, `mix format`, `mix test`) and `npm --prefix assets run test` before finishing changes.
- Use `Phoenix.Component.to_form/2` and `<.form for={@form} ...>` with unique DOM IDs; never access changesets directly in templates.
- Use LiveView streams (`phx-update="stream"`) for dynamic collections when building workspace UIs; use `phx-update="ignore"` for JS-managed terminal containers.
- Keep `docs/terminal-protocol.md` and `docs/adr/` synchronized with implementation changes.
- Exclude `:live` tests by default; only run live tests explicitly against an isolated temporary Rex server (`REXWEB_LIVE=1 REXWEB_REX_SOCKET=...`), never against a user's personal Rex server or config.
