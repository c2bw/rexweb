# RexWeb

A self-hosted browser client for [Rex](https://www.superlogical.com/rex/docs), built with Phoenix LiveView, `ghostty-web` and [`rex_ex`](https://hex.pm/packages/rex_ex).

![RexWeb split-pane workspace with live terminals, sidebar host switcher, and activity badges](docs/screenshots/workspace.png)

[Sign-in screen](docs/screenshots/login.png) · [Hosts & Activity screen](docs/screenshots/hosts.png)

> **Note:** RexWeb is an independent open-source project, not affiliated with Superlogical. It is made for **one operator on a private network**: loopback, SSH, Tailscale, WireGuard or a private HTTPS reverse proxy. Signing in gives shell access to your Rex hosts, so don't expose it to the public internet.

## Highlights

- **Real terminals:** Ghostty's WASM renderer, self-hosted and checksum-verified, over a dedicated WebSocket with backpressure.
- **Full workspace:** Sessions, tabs, split panes, floating layers, zoom, scrollback search and Undo Close.
- **Keyboard first:** Command Palette, editable shortcuts, prefix mode, copy mode, and themes including Ghostty imports.
- **Many hosts:** Local Unix sockets, external bridges and managed SSH tunnels, with explicit host-key approval and Rex identity pinning.
- **Activity at a glance:** See which agents are working, done or blocked on all hosts, and optionally their [token usage](docs/usage.md#token-usage).
- **Custom scripts:** Save prompts and start them in the coding harness of your choice.
- **Files and ports:** Single-file downloads and loopback port forwards.
- **Works on a phone:** Responsive layout, touch scrolling and a modifier-key toolbar.
- **Your sessions stay yours:** Closing or restarting RexWeb never ends a Rex session.

## Quick Start

This runs RexWeb in Docker on the Linux machine where Rex runs. Is Rex on another machine? See [Connect over SSH](#connect-over-ssh).

You need rootful Docker Engine with Docker Compose v2 or newer, Bash, Python 3 and curl, and a running Rex `1.0.1` server. Run the commands as the user who runs Rex, not as root.

**1. Create a folder with the setup script:**

```bash
mkdir rexweb && cd rexweb
install -d -m 0700 data
curl -fLO https://raw.githubusercontent.com/c2bw/rexweb/main/setup.sh
```

**2. Save this as `compose.yml`** (the same as [`deploy/docker-compose.local.yml`](deploy/docker-compose.local.yml)):

```yaml
services:
  rexweb:
    image: ${REXWEB_IMAGE:-ghcr.io/c2bw/rexweb:main}
    restart: unless-stopped
    ports:
      - "127.0.0.1:4000:4000"
    environment:
      PHX_HOST: "127.0.0.1"
      PORT: "4000"
      REXWEB_BIND_IP: "0.0.0.0"
      REXWEB_ALLOWED_ORIGINS: "http://127.0.0.1:4000"
      REXWEB_ALLOWED_HOSTS: "127.0.0.1,localhost"
      REXWEB_OPERATOR_USERNAME: "operator"
      SECRET_KEY_BASE_FILE: "/run/secrets/secret_key_base"
      REXWEB_OPERATOR_PASSWORD_HASH_FILE: "/run/secrets/operator_password_hash"
      REXWEB_REX_SOCKET: "/run/rex/server.sock"
      REXWEB_DATA_DIR: "/var/lib/rexweb"
    user: "${REXWEB_UID:?Set REXWEB_UID}:${REXWEB_GID:?Set REXWEB_GID}"
    volumes:
      - type: bind
        source: ./data
        target: /var/lib/rexweb
        bind:
          create_host_path: false
      - type: bind
        source: ${REXWEB_SOCKET_DIR:?Set REXWEB_SOCKET_DIR}
        target: /run/rex
        read_only: true
        bind:
          create_host_path: false
    secrets:
      - secret_key_base
      - operator_password_hash
    read_only: true
    tmpfs:
      - /tmp:noexec,nosuid,size=256m
      - /run/rexweb:mode=0700,uid=${REXWEB_UID},gid=${REXWEB_GID},size=16m
    security_opt:
      - no-new-privileges:true
    cap_drop:
      - ALL

secrets:
  secret_key_base:
    file: ./secrets/secret_key_base
  operator_password_hash:
    file: ./secrets/operator_password_hash
```

**3. Tell Compose about your user and Rex socket,** which is `server.sock` in this folder by default:

```bash
cat > .env <<EOF
REXWEB_UID=$(id -u)
REXWEB_GID=$(id -g)
REXWEB_SOCKET_DIR=/run/user/$(id -u)/rex
EOF
```

**4. Choose a password and start RexWeb:**

```bash
REXWEB_UID=$(id -u) REXWEB_GID=$(id -g) bash setup.sh   # at least 12 characters
docker compose up -d
```

**5. Open <http://127.0.0.1:4000>** and sign in as `operator` with that password. Your Rex sessions are under **Local Rex**.

To open it from another device, use an SSH tunnel (`ssh -L 4000:127.0.0.1:4000 user@host`) or [private HTTPS](docs/container-deployment.md#private-https-deployment-caddy-nginx-tailscale-serve).

### Update

```bash
docker compose pull && docker compose up -d
```

The `main` tag follows successful builds of `main`. To stay on one build, add `REXWEB_IMAGE=ghcr.io/c2bw/rexweb:sha-<full-commit-sha>` to `.env`.

### Connect over SSH

Without a local Rex, use the Compose file that has no socket mount. It needs no `.env`:

```bash
mkdir rexweb && cd rexweb
curl -fLO https://raw.githubusercontent.com/c2bw/rexweb/main/setup.sh
curl -fL https://raw.githubusercontent.com/c2bw/rexweb/main/deploy/docker-compose.remote.yml -o compose.yml
docker compose pull
bash setup.sh
docker compose up -d
```

Then, with either Compose file:

1. [Mount a dedicated SSH key](docs/container-deployment.md#remote-ssh-key) without a passphrase. SSH passwords are not supported.
2. In **Hosts & Activity**, add an SSH host and enter the key's path inside the container in **Mounted Key Path**.
3. Test the connection, compare the SSH fingerprint with a trusted source and approve it.
4. Test again, check the Rex host ID and pin it.
5. Click **Connect**, then **Select**.

The [container guide](docs/container-deployment.md) covers all settings, hosts from a config file, HTTPS, backups and troubleshooting.

## Run from Source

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

See the [native deployment guide](docs/deployment.md) for production settings and a systemd unit.

## Current Scope & Limitations (`v0.1.0`)

Intentionally gated or unavailable in `v0.1.0`:

- **File uploads & reverse port forwarding:** Downloads and local IPv4 loopback port forwarding (`127.0.0.1` → Rex host) are supported, but Rex `1.0.1` (API rev `31`) does not yet expose server-side file-upload or reverse-forwarding RPCs.
- **Native `https://` / Tailscale Rex transport:** Use local Unix sockets, `:bridge` endpoints, or managed `:ssh` tunnels instead.
- **Fresh mid-TUI primary-screen history:** Reattaching fresh while Vim/htop is open restores the active alternate screen and cursor, but prior primary-screen scrollback after exiting is not yet exposed by the snapshot-to-VT adapter (keeping an existing attachment open preserves it). See [Terminal Fidelity Roadmap](docs/terminal-fidelity-roadmap.md).
- **Multi-user / public-internet SaaS hosting:** Single-operator self-hosted use only.
- **Platform matrix:** The CI matrix targets Linux `amd64` and `arm64` containers and Chromium/Firefox/WebKit; physical iOS/Android/macOS Safari/Edge devices remain community test targets.

## Documentation

- **Use:** [Using RexWeb](docs/usage.md) · [Changelog](CHANGELOG.md)
- **Deploy:** [Containers](docs/container-deployment.md) · [Native](docs/deployment.md) · [Operations](docs/operations.md) · [Security model](docs/security.md) · [Reporting a vulnerability](SECURITY.md)
- **Internals:** [Architecture](docs/architecture.md) · [Terminal protocol](docs/terminal-protocol.md) · [Terminal fidelity roadmap](docs/terminal-fidelity-roadmap.md) · [Decision records](docs/adr)
- **Scope:** [Compatibility](docs/compatibility.md) · [Native client parity](docs/native-client-parity.md)
- **Develop:** [Contributing](CONTRIBUTING.md) · [Browser tests](e2e/README.md)

## License

MIT, see [LICENSE](LICENSE) and [third-party notices](priv/notices/README.md).
