# RexWeb Operations, Deployment, and Upgrades

## Supported Deployment Baseline

- **Server host:** Linux (`amd64` / `arm64`) running the RexWeb Phoenix release (or container) connected to local, bridged, or SSH-tunneled Rex (`1.0.1`, API revision `30`/`31`) hosts under a non-root OS user account.
- **Default bind:** `127.0.0.1:4000` (loopback only). Never run RexWeb or Rex as `root`.
- **Single-operator trust boundary:** An authenticated RexWeb session has shell access equivalent to the Rex OS account. Multi-tenant isolation and public internet exposure are unsupported.

## Secret & Password Provisioning

Generate `SECRET_KEY_BASE` and a PBKDF2-SHA256 operator password hash without placing plaintext passwords in shell history:

```sh
export SECRET_KEY_BASE="$(mix phx.gen.secret)"
read -s -p "Operator password: " REXWEB_RAW_PW && echo
REXWEB_OPERATOR_PASSWORD_HASH="$(REXWEB_RAW_PW="$REXWEB_RAW_PW" elixir -e '
  pw = System.fetch_env!("REXWEB_RAW_PW")
  salt = :crypto.strong_rand_bytes(16)
  dk = :crypto.pbkdf2_hmac(:sha256, pw, salt, 210_000, 32)
  IO.puts("pbkdf2_sha256$210000$#{Base.encode64(salt)}$#{Base.encode64(dk)}")
')"
unset REXWEB_RAW_PW
```

Store environment variables in a `0600` file owned by the operator user (e.g., `~/.config/rexweb/env`).

## Health & Readiness

- `GET /healthz` (**liveness**) returns `200 OK` with `{"status":"ok","check":"liveness","app":"rex_web","version":"..."}` and `Cache-Control: no-store`.
- `GET /readyz` (**Rex backend readiness**) probes the configured default Rex host and returns `200 OK` (`{"status":"ready","check":"readiness","rex_backend":"connected"}`) or `503 Service Unavailable` (`{"status":"unavailable","check":"readiness","rex_backend":"disconnected"}`, or `"unconfigured"` when running in remote-only mode with no default host). Neither endpoint exposes sessions, socket paths, or private state.

## Private Remote Access

Native `https://`/Tailscale Rex transport in `rex_ex` remains gated (see [ADR 0005](adr/0005-remote-transport-and-host-trust.md)); remote Rex hosts are supported via supervised OpenSSH Unix-to-Unix tunnels (`:ssh`) and externally managed bridges (`:bridge`). To access RexWeb itself from another device:

1. **SSH tunnel (recommended):** `ssh -L 4000:127.0.0.1:4000 user@rex-host` and browse `http://127.0.0.1:4000`.
2. **Private HTTPS reverse proxy:** Terminate TLS on a trusted private reverse proxy (e.g., Tailscale/WireGuard), forward WebSocket upgrades for `/live/websocket` and `/ws/terminal`, set `REXWEB_ALLOWED_ORIGINS=https://rex.private.example`, and set `REXWEB_SECURE_COOKIES=true`.

## Token Usage Tokens and `SECRET_KEY_BASE`

The token_flow access tokens typed in **Hosts & Activity** are stored encrypted with a key derived from `SECRET_KEY_BASE`.

- **After a change of `SECRET_KEY_BASE`** RexWeb starts as usual, but can't read those tokens. The URLs stay. Edit each such host, enter its token again and save. Tokens that the hosts config file names are read from their files and are not affected.
- **Backups:** A backup of the database is only useful for these tokens together with the same `SECRET_KEY_BASE`. Keep a copy of the key, but not beside the database backup: who has both can read the tokens.

## Upgrades and Rollback

1. Build the new release: `MIX_ENV=prod mix assets.deploy && MIX_ENV=prod mix release --overwrite`.
2. Stop the running RexWeb systemd user service (`systemctl --user stop rexweb`). Borrowed Rex sessions and running shells remain alive on the Rex server.
3. Replace the release directory and start the service (`systemctl --user start rexweb`).
4. Active browser tabs will detect disconnect, require reauthentication if session tokens rotated, and reattach with fresh verified `GHOSTSNP` snapshots.
5. **Rollback:** Stop the service, restore the previous release artifact, and start the service; Rex sessions remain unaffected.

**Token usage after a rollback:** A version without token usage leaves the saved token_flow URLs and tokens in the database, also when you remove a host there. If you then add a host with the same ID, a later upgrade gives it the old settings again. Remove the token usage of such a host in **Hosts & Activity** before the rollback, or check it after the upgrade.
