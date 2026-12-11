# RexWeb Deployment Guide

RexWeb is designed to run on the same Linux host as your Rex server, under the same unprivileged OS user account, bound to `127.0.0.1`.

## Required Production Environment Variables

Production releases refuse to start if any of these are missing:

- `PHX_SERVER=true` — starts the Bandit HTTP/WebSocket listener
- `SECRET_KEY_BASE` — generate with `mix phx.gen.secret`
- `REXWEB_OPERATOR_PASSWORD_HASH` — generate with:
  ```bash
  mix run --no-start -e 'IO.puts(RexWeb.Auth.hash_password("your-strong-password"))'
  ```
- `REXWEB_ALLOWED_ORIGINS` — comma-separated exact origins (no wildcards), e.g. `https://rex.internal` or `http://127.0.0.1:4000`
- `REXWEB_ALLOWED_HOSTS` — comma-separated exact `Host` header values (derived automatically from `REXWEB_ALLOWED_ORIGINS` if omitted)

Optional variables:
- `REXWEB_OPERATOR_USERNAME` (default: `operator`)
- `REXWEB_REX_SOCKET` (default: RexEx local Unix socket discovery, e.g. `/run/user/1000/rex/server.sock`)
- `PORT` (default: `4000`)
- `REXWEB_SCROLLBACK_LINES` (default `5000`, accepted range `0..20000`)

## Building a Production Release

```bash
mix deps.get --only prod
npm --prefix assets ci
MIX_ENV=prod mix assets.deploy
MIX_ENV=prod mix release
```

The release bundles all static JS/CSS assets and `priv/static/wasm/ghostty-vt-small.wasm` locally with zero external CDN dependencies.

## Accessing Remotely (Private Network Only)

Never bind production RexWeb directly to `0.0.0.0` on an untrusted network. Instead, keep RexWeb bound to `127.0.0.1:4000` and use one of:

1. **SSH local port forward (simplest):**
   ```bash
   ssh -L 4000:127.0.0.1:4000 user@rex-host
   ```
   Set `REXWEB_ALLOWED_ORIGINS=http://127.0.0.1:4000,http://localhost:4000` and open `http://127.0.0.1:4000` locally.
2. **Private HTTPS reverse proxy / Tailscale Serve:**
   Terminate TLS in Caddy/Nginx/Tailscale Serve and proxy HTTP + WebSocket (`/live` and `/ws/terminal`) to `http://127.0.0.1:4000`, preserving `Host` and `Origin` headers. Set `REXWEB_ALLOWED_ORIGINS=https://your-private-host`.

## systemd User Service

An opt-in example unit file is provided at [contrib/rexweb.service](../contrib/rexweb.service). It is not auto-installed.
