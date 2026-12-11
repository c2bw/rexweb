# RexWeb

A fast, self-hosted browser client for [Rex](https://www.superlogical.com/rex/docs), built with Phoenix LiveView, `ghostty-web`, and [`rex_ex`](https://hex.pm/packages/rex_ex).

> **Note:** RexWeb (`v0.1.0`) is an independent open-source project, not officially affiliated with Superlogical. It is designed for **single-operator, self-hosted Linux deployments** over loopback or a private network (SSH, Tailscale, WireGuard, or a private HTTPS reverse proxy) — not unauthenticated public-internet exposure.

## Highlights

- **Ghostty WASM terminal renderer:** Renders live terminals with `ghostty-web 0.4.0` (self-hosted, SRI + SHA-256 verified) and decodes Rex `GHOSTSNP` v1 snapshots locally. Terminal bytes stay on a dedicated binary WebSocket (`/ws/terminal`) with end-to-end backpressure — never inside LiveView assigns.
- **Full workspace control:** Sessions, tabs (drag-and-drop & keyboard reorder, cross-session transfer), recursive split panes, zoom/swap/balance, floating layers, **Undo Close (`Ctrl+Shift+U`)** for panes, tabs, and sessions, scrollback search, and one-writer pane leases with takeover.
- **Command Palette & custom shortcuts:** Fuzzy-searchable Command Palette (`Ctrl+Shift+P`), interactive Shortcut Editor, prefix mode (`Ctrl+Shift+X`), Web Copy Mode (`Alt+Shift+C`), curated themes, and Ghostty theme import.
- **Multi-host & managed SSH:** Persistent SQLite host profiles (`Settings → Hosts` or declarative `REXWEB_HOSTS_CONFIG`), local Unix sockets, externally managed bridges, and supervised OpenSSH Unix-to-Unix tunnels with explicit first-connection host-key approval and Rex `host_id` pinning.
- **Port forwards, downloads & activity:** One-click IPv4 loopback port forwards (`127.0.0.1` only) with auto-detected listening ports, staged Linux single-file downloads, and a non-blocking global Activity Center.
- **Mobile-friendly & safe by default:** Keyboard-aware responsive layout, touch-swipe canvas scrolling, 40px modifier/Copy toolbar, PBKDF2-SHA256 operator login, strict Host/Origin/CSP checks, server-enforced destructive confirmations, and borrowed-session ownership (closing RexWeb never kills your Rex sessions).

## Quick Start

### Option 1: Docker Compose (Recommended)

Save [docker-compose.yml](docker-compose.yml) (or use [deploy/docker-compose.remote.yml](deploy/docker-compose.remote.yml) if connecting only to remote SSH/bridge hosts with no local Rex server):

```yaml
services:
  rexweb:
    image: ghcr.io/c2bw/rexweb:latest
    restart: unless-stopped
    ports:
      - "127.0.0.1:4000:4000"
    environment:
      PHX_HOST: "127.0.0.1"
      REXWEB_ALLOWED_ORIGINS: "http://127.0.0.1:4000"
      REXWEB_ALLOWED_HOSTS: "127.0.0.1,localhost"
      REXWEB_OPERATOR_USERNAME: "operator"
      SECRET_KEY_BASE_FILE: "/run/secrets/secret_key_base"
      REXWEB_OPERATOR_PASSWORD_HASH_FILE: "/run/secrets/operator_password_hash"
      REXWEB_REX_SOCKET: "/run/rex/rex.sock"
      REXWEB_DATA_DIR: "/var/lib/rexweb"
    volumes:
      - rexweb_data:/var/lib/rexweb
      - ${XDG_RUNTIME_DIR:-/run/user/1000}/rex/rex.sock:/run/rex/rex.sock
    secrets:
      - secret_key_base
      - operator_password_hash
    read_only: true
    tmpfs:
      - /tmp:noexec,nosuid,size=64m
      - /run/rexweb:mode=0700,uid=10001,gid=10001,size=16m
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL

volumes:
  rexweb_data:

secrets:
  secret_key_base:
    file: ./secrets/secret_key_base
  operator_password_hash:
    file: ./secrets/operator_password_hash
```

Generate the two secret files and start RexWeb:

```bash
mkdir -p secrets && chmod 700 secrets
openssl rand -hex 64 > secrets/secret_key_base
docker compose run --rm --entrypoint /app/bin/rex_web rexweb \
  eval 'IO.puts(RexWeb.Auth.hash_password("your-strong-password"))' \
  > secrets/operator_password_hash
chmod 600 secrets/*

docker compose up -d
```

See [docs/container-deployment.md](docs/container-deployment.md) for UID/GID socket mounts, declarative `hosts.json`, and private HTTPS setup (Caddy / Nginx / Tailscale Serve).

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

## Current Scope & Limitations (`v0.1.0`)

Intentionally gated or unavailable in `v0.1.0`:

- **File uploads & reverse port forwarding:** Downloads and local IPv4 loopback port forwarding (`127.0.0.1` → Rex host) are supported, but Rex `1.0.1` (API rev `31`) does not yet expose server-side file-upload or reverse-forwarding RPCs.
- **Native `https://` / Tailscale Rex transport:** Use local Unix sockets, `:bridge` endpoints, or managed `:ssh` tunnels instead.
- **Fresh mid-TUI primary-screen history:** Reattaching fresh while Vim/htop is open restores the active alternate screen and cursor, but prior primary-screen scrollback after exiting is not yet exposed by the snapshot-to-VT adapter (keeping an existing attachment open preserves it). See [Terminal Fidelity Roadmap](docs/terminal-fidelity-roadmap.md).
- **Multi-user / public-internet SaaS hosting:** Single-operator self-hosted use only.
- **Platform matrix:** Automated verification covers Linux `amd64` and `arm64` containers and Chromium/Firefox/WebKit; physical iOS/Android/macOS Safari/Edge devices remain community test targets.

## Documentation

- [Container Deployment & SQLite Config](docs/container-deployment.md)
- [Native Deployment](docs/deployment.md) · [Operations](docs/operations.md)
- [Architecture](docs/architecture.md) · [Terminal Protocol](docs/terminal-protocol.md) · [Terminal Fidelity Roadmap](docs/terminal-fidelity-roadmap.md)
- [Security Model](docs/security.md) · [SECURITY.md](SECURITY.md)
- [Compatibility Matrix](docs/compatibility.md) · [Native Client Parity](docs/native-client-parity.md) · [Changelog](CHANGELOG.md)
- [Contributing](CONTRIBUTING.md) · [E2E Verification Guide](e2e/README.md)

## License

MIT — see [LICENSE](LICENSE) and [priv/notices/README.md](priv/notices/README.md).
