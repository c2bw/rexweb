# Container Deployment & Persistent Host Configuration

RexWeb ships a multi-stage `Dockerfile` that builds the Phoenix production release and verified `ghostty-web` / `libghostty-vt` WASM assets into a minimal `Debian Trixie` runtime image running as unprivileged user `rexweb` (`10001:10001`).

## Security Defaults

- **Native Phoenix releases** continue to bind `127.0.0.1:4000` by default (`REXWEB_BIND_IP` defaults to `127.0.0.1`).
- **Container images** set `REXWEB_BIND_IP=0.0.0.0` so Docker port publishing works, while the provided Compose files publish strictly to host loopback (`127.0.0.1:4000:4000`).
- **No privileged mode or Docker daemon socket** is required.
- **Secrets via mounted files:** Use `SECRET_KEY_BASE_FILE` and `REXWEB_OPERATOR_PASSWORD_HASH_FILE` instead of baking secrets into images or shell history.

## Environment Variables

| Variable | Required (Prod) | Default | Description |
| --- | --- | --- | --- |
| `PHX_SERVER` | Yes | `true` in Docker | Starts the Bandit HTTP/WebSocket server |
| `PHX_HOST` | No | `127.0.0.1` | Hostname used for Phoenix endpoint URLs |
| `SECRET_KEY_BASE` / `SECRET_KEY_BASE_FILE` | Yes | — | 64+ byte Phoenix signing secret |
| `REXWEB_OPERATOR_USERNAME` | No | `operator` | Single-operator login username |
| `REXWEB_OPERATOR_PASSWORD_HASH` / `REXWEB_OPERATOR_PASSWORD_HASH_FILE` | Yes | — | PBKDF2-SHA256 hash from `RexWeb.Auth.hash_password/1` |
| `REXWEB_ALLOWED_ORIGINS` | Yes | — | Comma-separated exact allowed browser origins (no wildcards) |
| `REXWEB_ALLOWED_HOSTS` | No | Derived from origins | Comma-separated exact allowed `Host` headers |
| `REXWEB_SECURE_COOKIES` | No | `false` | Set `true` when terminating HTTPS on a reverse proxy |
| `REXWEB_BIND_IP` | No | `127.0.0.1` (`0.0.0.0` in Docker) | HTTP listener IP (`IPv4` or `IPv6`) |
| `PORT` | No | `4000` | HTTP listener port |
| `REXWEB_SCROLLBACK_LINES` | No | `5000` | Terminal scrollback cap (`0..20000`) |
| `REXWEB_DATA_DIR` | No | unset (`/var/lib/rexweb` in Docker) | Persistent data directory (`rexweb.db` SQLite WAL store, `0700`/`0600`) |
| `REXWEB_NO_LOCAL_HOST` | No | `false` | Set `1` to disable seeding a default `"local"` Unix socket host, [unless it was saved](#local-rex-after-saving) |
| `REXWEB_REX_SOCKET` | No | Rex default | Explicit Unix socket path for the `"local"` host profile, [until it is saved](#local-rex-after-saving) |
| `REXWEB_HOSTS_CONFIG` | No | — | Path to a declarative JSON host configuration file |
| `REXWEB_HOSTS_JSON` | No | — | Inline declarative JSON host configuration |

## Declarative Host Configuration (`REXWEB_HOSTS_CONFIG`)

Invalid entries, duplicate IDs, inline private keys/passwords, or unknown/disabled `default_host` references fail startup explicitly with no silent fallback.

```json
{
  "default_host": "bridge-prod",
  "hosts": [
    {
      "id": "bridge-prod",
      "name": "Production Bridge",
      "kind": "bridge",
      "socket_path": "/run/rex/prod-bridge.sock",
      "expected_host_id": "rex-prod-host-id"
    },
    {
      "id": "build-ssh",
      "name": "Build Box (SSH)",
      "kind": "ssh",
      "ssh_host": "build.internal",
      "ssh_user": "rexop",
      "ssh_port": 22,
      "remote_socket_path": "/run/user/1000/rex/server.sock",
      "identity_file": "/run/secrets/build_id_ed25519",
      "known_hosts_path": "/var/lib/rexweb/known_hosts",
      "token_flow_url": "https://tokens.example.com",
      "token_flow_token_file": "/run/keys/token_flow_build"
    }
  ]
}
```

`token_flow_url` and `token_flow_token_file` are optional and only work together, see [Token usage](#token-usage).

## Token usage

RexWeb can show the [token usage](usage.md#token-usage) that a token_flow reports for a host. Enter its URL and token in **Hosts & Activity**, or set both fields of the host in the config file:

| Field | Meaning |
| --- | --- |
| `token_flow_url` | Address of that host's token_flow, `http` or `https` |
| `token_flow_token_file` | Absolute path, in RexWeb's container, of a file that holds its access token (32 to 512 characters, without spaces) |

RexWeb reads the file when it starts, and does not start if a field or the file is missing or bad. Such settings can't be edited in the browser. After the token changes, mount a fresh copy and recreate the container.

### Token and config file

token_flow keeps its token readable for its own user only. Give RexWeb a private copy that its UID can read: `10001:10001` with the remote example, your `REXWEB_UID:REXWEB_GID` with the local one.

```sh
install -m 0400 /path/to/token_flow/secrets/token secrets/token_flow_build
sudo chown 10001:10001 secrets/token_flow_build
```

```yaml
# compose.override.yml (add to the one you have, if any)
services:
  rexweb:
    environment:
      REXWEB_HOSTS_CONFIG: /run/config/hosts.json
    volumes:
      - type: bind
        source: ./hosts.json
        target: /run/config/hosts.json
        read_only: true
        bind:
          create_host_path: false
      - type: bind
        source: ./secrets/token_flow_build
        target: /run/keys/token_flow_build
        read_only: true
        bind:
          create_host_path: false
```

`hosts.json` must be readable by that UID too. A token typed in the browser needs neither file.

### Reaching token_flow from the container

Inside RexWeb's container, `127.0.0.1` is that container itself, not your machine. The address `http://127.0.0.1:4100`, where token_flow publishes by default, therefore doesn't work.

**token_flow on the same machine:** put both containers on a Docker network of their own and use token_flow's service name. Nothing more has to be published. Create the network once:

```sh
docker network create token-usage
```

Add this next to token_flow's `compose.yml`:

```yaml
# compose.override.yml of token_flow
services:
  token_flow:
    networks: [default, usage]
networks:
  usage:
    name: token-usage
    external: true
```

and this to RexWeb's override:

```yaml
# compose.override.yml of RexWeb
services:
  rexweb:
    networks: [default, usage]
networks:
  usage:
    name: token-usage
    external: true
```

Run `docker compose up -d` in both folders and use `http://token_flow:4100` as the URL. The host form warns about plain `http://` here too; this traffic stays on that Docker network.

**token_flow on another machine:** there, publish it on an address that RexWeb can reach, by setting `TOKEN_FLOW_ADDRESS` in token_flow's `.env` and running `docker compose up -d`:

```sh
TOKEN_FLOW_ADDRESS=192.168.1.10
```

Use `http://192.168.1.10:4100` as the URL. **Plain `http://` sends the token and the counts unencrypted**, and whoever can read the traffic can take the token. Do this only on a network you trust, and note that Docker's published ports pass by firewalls such as `ufw`. Otherwise leave the address at `127.0.0.1`, put a reverse proxy with HTTPS in front of token_flow and use its `https://` URL. RexWeb must trust its certificate, see [below](#https-with-a-private-ca).

A RexWeb that runs without a container on the same machine as token_flow uses `http://127.0.0.1:4100`.

### HTTPS with a private CA

RexWeb accepts a certificate only if the system store of its container trusts it. The image has the usual public CAs. These issue nothing for private names such as `tokens.build.internal`, so there the certificate comes from a CA of your own, for example the one that Caddy creates. Until the container trusts it, RexWeb says that the certificate isn't trusted.

RexWeb reads the store from the single file `/etc/ssl/certs/ca-certificates.crt`. Mounting your CA certificate next to it or in `/usr/local/share/ca-certificates`, or setting `SSL_CERT_FILE`, has no effect. Make a copy of that file with your CA certificate (PEM) added, next to `compose.yml`:

```sh
docker run --rm --entrypoint cat ghcr.io/c2bw/rexweb:main /etc/ssl/certs/ca-certificates.crt > ca-certificates.crt
cat /path/to/private-ca.crt >> ca-certificates.crt
chmod 0644 ca-certificates.crt
```

```yaml
# compose.override.yml (add to the one you have, if any)
services:
  rexweb:
    volumes:
      - type: bind
        source: ./ca-certificates.crt
        target: /etc/ssl/certs/ca-certificates.crt
        read_only: true
        bind:
          create_host_path: false
```

Then run `docker compose up -d --force-recreate rexweb`, as RexWeb reads the file only once. Repeat all of it after an image update, so that the public CAs stay current.

If you build an image of your own anyway, add the CA there instead. The name must end in `.crt`:

```dockerfile
FROM ghcr.io/c2bw/rexweb:main
USER root
COPY private-ca.crt /usr/local/share/ca-certificates/private-ca.crt
RUN update-ca-certificates
USER 10001:10001
```

Build it with a tag of its own, such as `docker build --pull -t rexweb:private-ca .`, set `REXWEB_IMAGE=rexweb:private-ca` in the `.env` file next to `compose.yml`, and run `docker compose up -d`.

## Health & Readiness Probes

- **`GET /healthz`** (`200 OK`): Application liveness (used by Docker `HEALTHCHECK`).
- **`GET /readyz`** (`200 OK` or `503 Service Unavailable`): Verifies live connectivity to the configured `default_host_id` via `RexEx.Server.readiness/2`. Returns `503` with `rex_backend: "unconfigured"` when no default host is configured, or `"disconnected"` when unreachable.

## Quick Build & Smoke Run

```bash
docker build -t rexweb:dev .
```

Both Compose examples run the same RexWeb image and let you select the active Rex host in **Hosts & Activity**. The difference is which host resources Docker makes available to RexWeb.

| Compose example | When to use it |
| --- | --- |
| [Without a local socket mount](../deploy/docker-compose.remote.yml) | Add and select SSH hosts in the browser. A fresh setup starts without any host profiles. |
| [With a local socket mount](../deploy/docker-compose.local.yml) | Connect directly to Rex on the Docker host. Compose mounts the socket directory and a fresh setup starts with a **Local Rex** profile. You can also add and select SSH hosts in the browser. |

## Mounted secret permissions

The remote Compose service runs as UID and GID `10001`. `setup.sh` creates a private `0700` host directory and sets both mounted files to `0400`, owned by that identity. On rootful Docker, the setup command can use the locally pulled image to set numeric ownership in the staging directory. The credential generator runs on the host and prompts without echo. Keep the two files with the Compose file if you move the installation.

```sh
docker compose run --rm --entrypoint /bin/sh rexweb -ec '
  id
  for file in /run/secrets/secret_key_base /run/secrets/operator_password_hash; do
    test -r "$file"
    stat -c "%a %u:%g %n" "$file"
  done
'
```

## Remote SSH key

RexWeb runs OpenSSH in non-interactive batch mode (`BatchMode=yes`), so **SSH password login is not supported**. Create a dedicated passphrase-less client key for RexWeb (e.g. `ssh-keygen -t ed25519 -N "" -f rex_ssh_key`) and authorize its public key for the remote Linux account that owns and runs Rex. Use an account that permits OpenSSH Unix socket forwarding (`AllowStreamLocalForwarding`).

Mount the private key separately with mode `0400` and make it owned by the RexWeb container user. For the remote example, use `10001:10001` as shown below. For the local example, substitute the configured `REXWEB_UID:REXWEB_GID`. Make a private copy on the Docker host and add this Compose override next to `compose.yml`:

```sh
install -m 0400 /path/to/dedicated-client-key secrets/rex_ssh_key
sudo chown 10001:10001 secrets/rex_ssh_key
```

```yaml
# compose.override.yml
services:
  rexweb:
    volumes:
      - type: bind
        source: ./secrets/rex_ssh_key
        target: /run/keys/rex_ssh_key
        read_only: true
        bind:
          create_host_path: false
```

Run `docker compose up -d` again, then enter the **in-container path** (`/run/keys/rex_ssh_key`) in **Mounted Key Path** (never paste private key contents). For security, RexWeb never sends server-side paths back to the browser — when you reopen **Edit**, **Mounted Key Path** and **Remote Socket** appear blank and keep their saved values if left blank. Set the SSH address as reachable from inside Docker. Enter the absolute remote Rex socket path if SSH's non-interactive `PATH` cannot find `rex`. Verify the SSH fingerprint and Rex host identity through a trusted channel before approving either.

### Troubleshooting SSH tunnels in Docker

- **Local socket bind failure (`/run/rexweb`):** Ensure the `/run/rexweb` `tmpfs` mount in `compose.yml` uses the exact container UID/GID (`uid=10001,gid=10001` for `docker-compose.remote.yml`, or `uid=${REXWEB_UID},gid=${REXWEB_GID}` for `docker-compose.local.yml`), then run `docker compose up -d --force-recreate`.
- **Key path / auth debugging:** Test the exact non-interactive command RexWeb runs from inside the container (RexWeb stores approved host keys in `/var/lib/rexweb/known_hosts`):
  ```sh
  docker compose exec rexweb ssh -v \
    -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile=/var/lib/rexweb/known_hosts -o GlobalKnownHostsFile=/dev/null \
    -i /run/keys/rex_ssh_key -p 22 <user>@<host> rex server status --json
  ```

## Local Rex socket

Save [deploy/docker-compose.local.yml](../deploy/docker-compose.local.yml) as `compose.yml` instead of the remote example. Rex checks Unix peer credentials. Run Compose with the same numeric UID and GID as the Rex server user and use a dedicated directory containing `server.sock`.

```sh
cat > .env <<EOF
REXWEB_UID=$(id -u)
REXWEB_GID=$(id -g)
REXWEB_SOCKET_DIR=/run/user/$(id -u)/rex
EOF
install -d -m 0700 data
REXWEB_UID=$(id -u) REXWEB_GID=$(id -g) bash setup.sh
docker compose up -d
```

Keep the directory mounted across Rex restarts. Rex can recreate `server.sock` inside it and RexWeb will resolve the new socket inode. If your Rex socket uses a different filename, set `REXWEB_REX_SOCKET` in Compose before you save **Local Rex** for the first time, see [below](#local-rex-after-saving). For declarative bridge hosts, mount their dedicated socket directories using the same bind mount pattern.

Select **Local Rex** in **Hosts & Activity**. If your saved host list already has other profiles and **Local Rex** is missing, add a **Local Unix Socket** profile with the container path `/run/rex/server.sock`.

### Local Rex after saving

At first **Local Rex** isn't stored, and each start creates it from `REXWEB_REX_SOCKET`. **Save Host** in its form stores it with that socket path, also if you only filled in its token usage. From then on, later changes of `REXWEB_REX_SOCKET` and `REXWEB_NO_LOCAL_HOST` don't affect it. Only if `REXWEB_REX_SOCKET` was unset when you saved, a path set later still counts.

- **To change the socket path:** **Edit** the host, enter the new container path as its socket path and save.
- **To get rid of the host:** make another host the default, then remove **Local Rex**.

## Private HTTPS Deployment (Caddy, Nginx, Tailscale Serve)

Publish RexWeb strictly on `127.0.0.1:4000` and terminate private TLS in front of it. Always set `REXWEB_ALLOWED_ORIGINS` and `REXWEB_ALLOWED_HOSTS` to the exact HTTPS origin/host.

### Caddy
```caddyfile
rex.internal {
    reverse_proxy 127.0.0.1:4000
}
```

### Nginx (with WebSocket upgrade)
```nginx
server {
    listen 443 ssl;
    server_name rex.internal;

    location / {
        proxy_pass http://127.0.0.1:4000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_read_timeout 3600s;
    }
}
```

### Tailscale Serve
```bash
tailscale serve --bg http://127.0.0.1:4000
```

## Container Loopback Port Forwards (Important)

Loopback port forwards opened via RexWeb (`RexEx.Forwards.open/4`) bind `127.0.0.1:<port>` **inside the RexWeb container's network namespace**. They are **not** automatically reachable from the Docker host or your browser, and RexWeb intentionally refuses to act as an unrestricted HTTP/TCP proxy to forwarded ports.

Safe ways to access a forwarded service:
1. Use a direct SSH local forward from your workstation (`ssh -L 3000:127.0.0.1:3000 user@rex-host`) to the target Rex host.
2. When running RexWeb natively (non-container Phoenix release), `127.0.0.1:<port>` binds directly on the host loopback interface.

## Upgrades, Backups & Restoration

- **Persistent state:** All persisted host profiles, their token usage settings, default-host selection, operator preferences, and SSH `known_hosts` live in `/var/lib/rexweb` (`rexweb.db` + `known_hosts`).
- **Backup:** Stop the container cleanly (`docker compose stop` — `SIGTERM` flushes SQLite WAL) and archive the `rexweb_data` volume (e.g. `tar -czf rexweb-backup.tar.gz -C /var/lib/rexweb .`).
- **Tokens:** Saved token_flow tokens can only be read with the same `SECRET_KEY_BASE`, see [Operations](operations.md#token-usage-tokens-and-secret_key_base).
- **Restore:** Extract the archive into `/var/lib/rexweb` with `0700` directory / `0600` file permissions before starting the container.
- **Upgrade:** Pull/build the new image tag and run `docker compose up -d`. Borrowed Rex sessions on local or remote Rex hosts remain running across RexWeb container restarts and upgrades.
- **Native Phoenix releases:** Non-containerized Linux release tarballs (`MIX_ENV=prod mix release`) remain fully supported and continue defaulting to `127.0.0.1:4000`.

