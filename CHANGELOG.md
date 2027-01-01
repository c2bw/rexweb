# Changelog

All notable changes to RexWeb are documented in this file.

## Unreleased

### Interface

- New look in the style of the native Rex client, with the layout unchanged. The bars and the sidebar share one surface with the panes floating on it, tabs sit in one rounded track, and selection and focus are neutral. Mint now marks only done, connected and the main action.
- Panes without focus are slightly dimmed (not in High Contrast), and with a mouse their buttons appear on hover or keyboard focus. The Dark and Light terminal themes have new background, text, cursor and selection colours.
- After a page load or a change of tab, the keyboard is in the focused pane. Before, the pane that opened last took it, so typed text could go to another terminal.
- A resize no longer moves the cursor into the text before it. Before, an answer typed at a waiting question could appear on top of the question, although the program received it correctly.

### Token usage

- Optional token usage of coding harnesses, per host, from a separate token_flow service that you run ([ADR 0007](docs/adr/0007-token-usage-from-token-flow.md), [setup](docs/usage.md#token-usage)). The host form takes its URL and access token and can test them. The hosts config file takes `token_flow_url` and `token_flow_token_file`.
- The top bar shows the rate of new input and output tokens. A drawer, also opened by **Open Token Usage** in the Command Palette, shows timeframes from 5 minutes to a year, one host or all, a chart and each harness.
- The rate is the mean of the last 30 seconds and is asked for every 5 seconds, so it follows the use closely. It needs a token_flow of the same age, as older ones answer with the mean of a minute.
- A second chart and table in the drawer show the usage by model. Every used model is shown individually in both the chart and the table below (up to fifteen models have their own colours, and any beyond that share the neutral colour). Both tables sit directly below their charts. It needs a token_flow that reports models; the drawer names hosts whose token_flow is too old.
- The SQLite database now holds access tokens, encrypted with a key derived from `SECRET_KEY_BASE`. After a change of `SECRET_KEY_BASE`, enter them again.
- Saving only the token usage fields of a host leaves its terminals and tunnels connected.
- Saving a host that another tab has removed meanwhile no longer creates it again.

### Installation

- The local Compose example expects Rex's default socket name, `server.sock`. Before, it expected `rex.sock`, so it didn't find a Rex server with default settings. If your socket has another name, set `REXWEB_REX_SOCKET`.
- The `docker-compose.yml` in the repository root is gone. It was a copy of `deploy/docker-compose.local.yml`.

### Security

- Update `phoenix_live_view` to 1.1.36 (CVE-2026-147458, CVE-2026-144882, CVE-2026-134907) and `plug` to 1.21.0 (CVE-2026-155471).

## v0.1.0 (Initial Public Release)

### Installation and verification

- Generate the Phoenix signing secret and operator password hash with `setup.sh`. The remote Compose deployment boots without a local Rex server or a declarative hosts file.
- The Compose examples use read-only secret mounts. Local Rex uses a dedicated directory mount so Phoenix resolves the replacement socket after Rex restarts.
- SSH tunnels and trust approvals track the host profile revision. Connection edits retire old tunnels, terminal grants, and dependent resources. SSH discovery and host-key probes have hard deadlines.
- Images target Linux amd64 and arm64. See the [installation instructions](README.md#quick-start) and [verification guide](e2e/README.md).

### Core Terminal & Workspace
- **Ghostty WASM renderer (`ghostty-web 0.4.0`, [ADR 0006](docs/adr/0006-ghostty-web-renderer.md)):** Self-hosted, SRI + SHA-256-verified `libghostty-vt` WASM renderer paired with `ghostty-vt-small.wasm` for deterministic `GHOSTSNP` v1 snapshot hydration on localhost, HTTPS, and plain-HTTP LAN origins (`crypto.subtle` optional).
- **Dedicated binary WebSocket data plane (`/ws/terminal`, `rexweb.terminal.v1`):** Isolates high-frequency terminal bytes from LiveView with renderer-driven `RexEx.Terminals.ack_stream/2` backpressure, bounded queues, zero-dependency `BufferSearch`, SGR mouse click/drag/wheel, and drained `processTerminalResponses` to keep Rex as the single authoritative PTY query responder.
- **Full workspace & layout control (`rex_ex 0.1.2`):** Sessions sidebar (create, search/filter, inline rename, server-confirmed destroy), tabs (create, switch, inline rename, pointer drag-and-drop & keyboard reorder, cross-session transfer, server-confirmed close), recursive splits, drag-to-resize dividers, pane zoom/swap/balance, floating layer overlays (`RexEx.Layers`), **Undo Close (`Ctrl+Shift+U`)** restoring closed panes, tabs, and sessions with original IDs and live shell processes (`RexEx.Clients.undo_close/1`), and one-writer pane leases with explicit takeover.
- **Command Palette, interactive Shortcut Editor & Web Copy Mode:** Fuzzy-searchable Command Palette (`Ctrl+Shift+P`), interactive Keyboard Shortcut Editor with browser-reserved shortcut guards and prefix mode (`Ctrl+Shift+X`), IME/password guards, Web Copy Mode (`Alt+Shift+C`), curated themes, and inert Ghostty theme import.

### Multi-Host, Remote SSH & Containerization
- **Production Docker container & Compose examples:** Multi-stage `Dockerfile` (Elixir 1.20/OTP 29, Node.js 22, Debian Trixie), unprivileged `rexweb` user (`10001:10001`), configurable `REXWEB_BIND_IP` (native default remains `127.0.0.1`), mounted secret files (`SECRET_KEY_BASE_FILE`, `REXWEB_OPERATOR_PASSWORD_HASH_FILE`), graceful `SIGTERM` shutdown, `/healthz` vs `/readyz` probes, and [docs/container-deployment.md](docs/container-deployment.md).
- **Persistent SQLite host configuration (`RexWeb.Store` / `HostRegistry`):** WAL-mode SQLite persistence (`$REXWEB_DATA_DIR/rexweb.db`, `0700`/`0600`) for `:local_unix`, `:bridge`, and `:ssh` host profiles, default host selection, operator preferences, validated declarative config (`REXWEB_HOSTS_CONFIG` / `REXWEB_HOSTS_JSON`), and no-local-Rex mode (`REXWEB_NO_LOCAL_HOST=1`).
- **Hosts & Activity UI & Managed OpenSSH bridges (`RexWeb.SSH.Manager` / `Tunnel` / `Trust`):** Add/edit/remove/test/default/connect/disconnect hosts, supervised OpenSSH Unix-to-Unix socket forwarding via `RexEx.Endpoint.bridge/3` (`data: true`) with structured args (`StrictHostKeyChecking=yes`, `BatchMode=yes`, `ExitOnForwardFailure=yes`, `IdentitiesOnly=yes`), explicit first-connection SHA-256 host-key approval, independent Rex `host_id` pinning, fail-closed changed-key/identity-mismatch handling, and actionable trust reset.
- **Global activity center, loopback forwards & staged file downloads:** Non-blocking bounded `RexWeb.Activity.Service` with fair round-robin rotation beyond session/block caps and mid-poll host fencing; supervised IPv4 loopback forwards (`RexEx.Forwards.open/close`) with one-click detected listening ports (`RexEx.Terminals.ports/2`); bounded `RexEx.Files.download/5` into private `0700` staging directories with single-use `/downloads/:token` redemption and TTL cleanup.
- **Responsive mobile UI & PWA manifest:** `h-dvh` + `visualViewport` layout, slide-over sessions drawer, single-pane focus switcher, `<canvas>` touch-swipe scrolling, 40px touch modifier & Copy toolbar, and standalone `/manifest.webmanifest` (no offline terminal cache).

### Security & Explicitly Gated Scope
- Single-operator PBKDF2-SHA256 login, rate limiting, Host/exact-Origin validation, strict CSP (`'wasm-unsafe-eval'`), server-owned destructive confirmations at every LiveView boundary, host/generation/session fencing for upstream `RexBridge` actions (`RexEx.Clients.reply/3`), and borrowed-session ownership (never destroys Rex sessions on disconnect/restart).
- Explicitly gated in `v0.1.0`: native `https://`/Tailscale remote transport, file uploads, reverse port forwarding, custom client action registration during connect, raw non-UTF-8 mouse input, and inactive primary-screen restoration on fresh mid-TUI reattach (see [docs/terminal-fidelity-roadmap.md](docs/terminal-fidelity-roadmap.md)).
