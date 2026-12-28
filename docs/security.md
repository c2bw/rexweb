# RexWeb Security Model & Threat Review

## Trust Boundary

RexWeb is a **single-operator** self-hosted client. The Phoenix process connects to local Rex Unix sockets, externally bridged sockets, or supervised OpenSSH Unix-to-Unix tunnels. An authenticated interactive terminal grants shell access equivalent to the OS account running Rex on the connected host.

- **Not multi-tenant:** Separate Rex sessions are not OS isolation boundaries.
- **Never run as root:** Run Rex and RexWeb under a dedicated unprivileged user account.
- **No public internet exposure:** Bind to `127.0.0.1` in production and access remotely only over an authenticated private network (e.g., SSH port forward, WireGuard, or Tailscale Serve with HTTPS).

## Controls Implemented

| Control | Implementation |
| --- | --- |
| Mandatory authentication | Single-operator PBKDF2-HMAC-SHA256 (`210,000` iterations, random 16-byte salt, constant-time `:crypto.hash_equals/2`) in `RexWeb.Auth`. No default password is ever shipped; production refuses to boot without `REXWEB_OPERATOR_PASSWORD_HASH`. |
| Login hardening | Per-IP rate limiting (`10` failures / `60s`), generic failure message, session ID rotation on login, `HttpOnly` + `SameSite=Strict` cookies, CSRF protection on all state-changing routes. |
| Login lifetime | Each successful password sign-in starts a seven-day window. Closing the browser preserves the cookie. Restarting RexWeb clears the in-memory session registry and requires a new sign-in. |
| Immediate logout revocation | `POST /logout` revokes the session token in `RexWeb.Auth` and sends `:session_revoked` to terminate all active `TerminalSocket` connections immediately. |
| Host & Origin validation | `RexWebWeb.Plugs.Security.validate_host/2` enforces `allowed_hosts` on every request (DNS rebinding defense). `/ws/terminal` enforces exact `Origin` matching (rejecting missing, `null`, or mismatched origins) plus an active session cookie before upgrade. |
| Single-use terminal grants | LiveView verifies `{session_id, block_id}` against the authoritative `session.view` before issuing a 30s single-use grant. Redeemed atomically in `RexWeb.Auth` on the first JSON `auth` frame (5s pre-auth timeout; never in query strings). |
| Content Security Policy | `default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; object-src 'none'; frame-ancestors 'none'` plus `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `Cache-Control: no-store`. Zero inline `<script>` tags and zero external CDNs. |
| Untrusted terminal output | Rendered strictly through `ghostty-web` (never HTML injection); Rex APC control messages require an exact 64-bit unsigned `channel_nonce` match. |
| Secret & data redaction | Never logs passwords, session tokens, token_flow access tokens, grants, paste payloads, or terminal output. Browser `localStorage` stores only harmless UI preferences (`rexweb:theme`, `rexweb:custom_theme`, `rexweb:font_size`, `rexweb:font_family`, `rexweb:cursor_style`, `rexweb:cursor_blink`, `rexweb:keymap_overrides`), and `sessionStorage` stores only the per-tab selected session ID (`workspace_session`). |
| Resource bounds | Caps active sockets (`32`), input frames (`64 KiB`), paste payloads (`256 KiB`), snapshots (`8 MiB`, `15s` deadline), browser VT hydration (`32 MiB`), pending grants (`256`), outstanding live output (`256 KiB`, `10s` ACK deadline), and browser input queues (`64` entries and `256 KiB` of UTF-8). |

## Token Usage

Token usage is optional. With it, RexWeb keeps one kind of secret and makes outgoing requests.

- **Stored tokens:** A token_flow access token typed in the host form is saved in the SQLite database, encrypted with AES-256-GCM under a key derived from `SECRET_KEY_BASE` and bound to its host and URL, so a URL changed in the database doesn't get the token. This protects a copied database or backup that comes without the key. It does not protect against a compromised server, which has both. A token from the hosts config file is read from its file and not written to the database.
- **Browser and logs:** A typed token goes to the server with the form. RexWeb never sends a saved token to the browser, and keeps tokens out of its logs.
- **Outgoing requests:** Only the server asks, at the addresses the operator enters (`http` or `https`, without user name, query or fragment). It can reach whatever the server can reach, including private addresses. It follows no redirects, ends a request after 8 seconds, reads at most 1 MB of a reply and 16 KB of its header, and checks the reply before using it. `https` certificates are checked against the system's trusted certificates ([private CA in a container](container-deployment.md#https-with-a-private-ca)).
- **Plain `http://`:** The token and the counts cross the network unencrypted, and whoever can read the traffic can take the token. The host form warns about this unless the address is loopback.
