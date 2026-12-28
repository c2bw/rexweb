# RexWeb

A simple, self-hosted browser client for [Rex](https://www.superlogical.com/rex/docs), built with Phoenix LiveView, `ghostty-web`, and [`rex_ex`](https://hex.pm/packages/rex_ex).

> **Note:** RexWeb (`v0.1.0`) is an independent open-source project, not officially affiliated with Superlogical. It is designed for **single-operator, self-hosted Linux deployments** over loopback or a private network (SSH, Tailscale, WireGuard, or a private HTTPS reverse proxy) — not unauthenticated public-internet exposure.

## Highlights

- **Ghostty WASM terminal renderer:** Renders live terminals with `ghostty-web 0.4.0` (self-hosted, SRI + SHA-256 verified) and decodes Rex `GHOSTSNP` v1 snapshots locally. Terminal bytes stay on a dedicated binary WebSocket (`/ws/terminal`) with end-to-end backpressure — never inside LiveView assigns.
- **Full workspace control:** Collapsible sessions sidebar with direct host switcher, Zen focus mode, tabs (drag-and-drop & keyboard reorder, cross-session transfer), recursive split panes, zoom/swap/balance, floating layers, **Undo Close (`Ctrl+Shift+U`)** for panes, tabs, and sessions, scrollback search, and one-writer pane leases with takeover.
- **Command Palette & custom shortcuts:** Fuzzy-searchable Command Palette (`Ctrl+Shift+P`), interactive Shortcut Editor, prefix mode (`Ctrl+Shift+X`), Web Copy Mode (`Alt+Shift+C`), curated themes, and Ghostty theme import.
- **Multi-host & managed SSH:** Persistent SQLite host profiles (**Hosts & Activity** or declarative `REXWEB_HOSTS_CONFIG`), local Unix sockets, externally managed bridges, and supervised OpenSSH Unix-to-Unix tunnels with explicit first-connection host-key approval and Rex `host_id` pinning.
- **Token usage (optional):** The tokens that Claude, Codex, AGY and Pi use on your hosts, as a live rate in the top bar and a drawer with charts from 5 minutes to a year. It needs your own [token_flow](#token-usage) on each host.
- **Port forwards, downloads & activity:** One-click IPv4 loopback port forwards (`127.0.0.1` only) with auto-detected listening ports, staged Linux single-file downloads, and a non-blocking global Activity Center with live state pills and status-filtered program cards.
- **Mobile-friendly & safe by default:** Keyboard-aware responsive layout, touch-swipe canvas scrolling, 40px modifier/Copy toolbar, PBKDF2-SHA256 operator login, strict Host/Origin/CSP checks, server-enforced destructive confirmations, and borrowed-session ownership (closing RexWeb never kills your Rex sessions).

Press `Alt+Shift+M` to move focus from the terminal to the toolbar. `Tab` and `Shift+Tab` navigate the controls. `Esc` closes the active panel, drawer, or prompt and returns focus. In a normal focused terminal, `Esc` and `Tab` are sent to Rex.

Drag a session by its handle to reorder the sidebar, or focus the handle and press Up or Down. Rex stores the order for the selected host.

Open **Custom scripts → Add harness** to save a name, an executable command on the Rex host, and optional CLI flags. There are no preconfigured harnesses. Quote flag values containing spaces. RexWeb appends the first message after `--` by default. For a CLI that expects a prompt flag, put a single `{prompt}` in **CLI flags**, for example `--prompt-interactive={prompt}` for AGY. A saved harness can be selected as the default in any script or chosen at run time.

Add any run-specific messages under the saved prompt, then choose a harness and Rex session. RexWeb sends the saved prompt and additional messages together as the harness's first message in a new tab. An existing session uses the focused pane's working directory when Rex can report it. You can also specify an absolute path on the host. Scripts and harnesses persist across RexWeb restarts when `REXWEB_DATA_DIR` is configured, as it is in Docker.

Drag to select and copy terminal text. Right-click with a selection to copy it again, or right-click with no selection to open the browser's Paste menu.

## Screenshots

[Sign-in](docs/screenshots/login.png) · [Hosts & Activity](docs/screenshots/hosts.png)

![RexWeb split-pane workspace with live terminals, sidebar host switcher, and activity badges](docs/screenshots/workspace.png)

## Quick Start

### Option 1: Docker Compose (Recommended)

Use a Linux host with rootful Docker Engine, Docker Compose v2 or newer, Bash, GNU coreutils, Python 3, and curl. Your Docker user needs permission to run containers.

Add and select Rex hosts in **Hosts & Activity**. Use the remote Compose example below for SSH hosts. If you also want to connect directly to a Rex server running on the Docker host, use the [local socket example](docs/container-deployment.md#local-rex-socket) to mount its socket directory.

```bash
mkdir rexweb && cd rexweb
curl -fLO https://raw.githubusercontent.com/c2bw/rexweb/main/setup.sh
curl -fL https://raw.githubusercontent.com/c2bw/rexweb/main/deploy/docker-compose.remote.yml -o compose.yml
docker compose pull
bash setup.sh
docker compose up -d
```

Both examples default to `ghcr.io/c2bw/rexweb:main`, which follows successful builds of `main`. For a fixed build, download the setup and Compose files from the same commit, set `REXWEB_IMAGE` in your Compose `.env` file to `ghcr.io/c2bw/rexweb:sha-<full-commit-sha>`, and export the same value before running `setup.sh`.

Open [RexWeb on loopback](http://127.0.0.1:4000/login) and sign in as `operator` with the password you entered during setup. In **Hosts & Activity**, add an SSH profile. SSH password authentication is not supported (OpenSSH runs in non-interactive `BatchMode`), so mount a dedicated passphrase-less SSH key first using the instructions below (or enable **Allow SSH Agent** for native installs) and enter the **in-container** key path in **Mounted Key Path**. Test the connection, compare the SSH host key fingerprint with a trusted source, and approve it. Test again, confirm the observed Rex host ID against the intended server, and pin the identity. Click **Connect**, choose **Select** on the host and open an existing session.

The [container deployment guide](docs/container-deployment.md) covers [mounting a dedicated SSH key](docs/container-deployment.md#remote-ssh-key), [using a local Rex socket](docs/container-deployment.md#local-rex-socket), declarative configuration, and private HTTPS.

### Option 2: Native Elixir / Phoenix

Requires **Elixir `1.18+`**, **Erlang/OTP `27+`**, **Node.js `22+`**, and a local **Rex `1.0.1`** server (API rev `31`).

```bash
# 1. Install dependencies & build assets
mix deps.get
npm --prefix assets ci
mix assets.setup
mix assets.build

# 2. Generate an operator password hash (no default password is shipped)
export REXWEB_OPERATOR_PASSWORD_HASH=$(mix run --no-start -e 'IO.puts(RexWeb.Auth.hash_password("your-strong-password"))')

# 3. Start RexWeb (binds 127.0.0.1:4000 by default)
mix phx.server
```

Open `http://127.0.0.1:4000/login` and sign in with `operator` (or `REXWEB_OPERATOR_USERNAME`) and your password.

For trusted-LAN development:

```bash
REXWEB_DEV_BIND=0.0.0.0 \
  REXWEB_ALLOWED_ORIGINS=http://your-host.lan:4000 \
  mix phx.server
```

To build a standalone production release:

```bash
MIX_ENV=prod mix deps.get --only prod
npm --prefix assets ci
MIX_ENV=prod mix assets.deploy
MIX_ENV=prod mix release --overwrite
```

## Token Usage

RexWeb can show how many tokens the coding harnesses on your hosts use. The numbers come from token_flow, a separate small service that reads the counts that Claude, Codex, AGY and Pi write to disk. RexWeb works without it.

1. Run your token_flow on each host whose usage you want to see, as the user who runs the harnesses there. Its README explains this and where its access token is.
2. In **Hosts & Activity**, add or edit the host and fill in **Token usage (optional)** with the token_flow URL and the access token.
3. Press **Test**, then **Save Host**. Saving these two fields leaves terminals and tunnels connected.

The top bar then shows the tokens per second over the last 30 seconds, for all hosts together: ↑ new input (including cache writes) and ↓ output. Click it, or run **Open Token Usage** in the Command Palette, for the drawer with a timeframe, one host or all of them, a chart and table by harness, and a chart and table by model (including cache reads). Where the top bar has no room for the button, use the palette. A dash means that a number isn't known, and the drawer usually says why.

The RexWeb server asks token_flow, not your browser, so the address has to work from there. In Docker, `127.0.0.1` is RexWeb's own container: see [reaching token_flow from the container](docs/container-deployment.md#token-usage). Over plain `http://` the token crosses the network unencrypted.

## Current Scope & Limitations (`v0.1.0`)

Intentionally gated or unavailable in `v0.1.0`:

- **File uploads & reverse port forwarding:** Downloads and local IPv4 loopback port forwarding (`127.0.0.1` → Rex host) are supported, but Rex `1.0.1` (API rev `31`) does not yet expose server-side file-upload or reverse-forwarding RPCs.
- **Native `https://` / Tailscale Rex transport:** Use local Unix sockets, `:bridge` endpoints, or managed `:ssh` tunnels instead.
- **Fresh mid-TUI primary-screen history:** Reattaching fresh while Vim/htop is open restores the active alternate screen and cursor, but prior primary-screen scrollback after exiting is not yet exposed by the snapshot-to-VT adapter (keeping an existing attachment open preserves it). See [Terminal Fidelity Roadmap](docs/terminal-fidelity-roadmap.md).
- **Multi-user / public-internet SaaS hosting:** Single-operator self-hosted use only.
- **Platform matrix:** The CI matrix targets Linux `amd64` and `arm64` containers and Chromium/Firefox/WebKit; physical iOS/Android/macOS Safari/Edge devices remain community test targets.

## Documentation

- [Container Deployment & SQLite Config](docs/container-deployment.md)
- [Native Deployment](docs/deployment.md) · [Operations](docs/operations.md)
- [Architecture](docs/architecture.md) · [Terminal Protocol](docs/terminal-protocol.md) · [Terminal Fidelity Roadmap](docs/terminal-fidelity-roadmap.md)
- [Security Model](docs/security.md) · [SECURITY.md](SECURITY.md)
- [Compatibility Matrix](docs/compatibility.md) · [Native Client Parity](docs/native-client-parity.md) · [Changelog](CHANGELOG.md)
- [Contributing](CONTRIBUTING.md) · [E2E Verification Guide](e2e/README.md)

## License

MIT — see [LICENSE](LICENSE) and [priv/notices/README.md](priv/notices/README.md).
