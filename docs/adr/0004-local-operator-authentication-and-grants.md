# ADR 0004: Local Operator Authentication, Origin Checks, and Single-Use Grants

**Status:** Accepted (M0, 2026-12-10)

## Context

Because the Phoenix process connects to the local Rex Unix socket under the operator's OS account, an interactive terminal grants shell access as that user. Even on `127.0.0.1`, malicious web pages and DNS rebinding attacks can target local HTTP/WebSocket endpoints if authentication, Host validation, or Origin checks are omitted.

## Decision

1. **Loopback-only default:** Bind exclusively to `127.0.0.1` in dev, test, and M0 prod configs.
2. **Mandatory single-operator authentication:**
   - PBKDF2-HMAC-SHA256 password hashing (`210,000` iterations, random 16-byte salt, constant-time `:crypto.hash_equals/2`) with no default password shipped.
   - Per-IP login rate limiting (`10` failed attempts / `60s`), generic failure message, session ID rotation on login, `HttpOnly` + `SameSite=Strict` cookie, CSRF protection on all state-changing routes.
   - Explicit logout (`POST /logout`) revokes the session token in `RexWeb.Auth` and immediately sends `:session_revoked` to terminate all active `TerminalSocket` connections for that session.
3. **Host & Origin enforcement:**
   - Every HTTP request validates `conn.host` against `allowed_hosts`.
   - `/ws/terminal` requires an exact `Origin` match against `allowed_origins` (rejecting missing, `null`, or mismatched origins) plus an active session cookie before WebSocket upgrade.
4. **Atomic single-use terminal grants:**
   - `WorkspaceLive` validates requested `{session_id, block_id}` against the server's discovered session list before issuing a 30-second single-use grant bound to `{session_token, rex_session_id, block_id, writable, generation}`.
   - Browser transmits the grant in the first JSON `auth` frame (never in URL query strings) within a 5-second pre-auth timeout; `RexWeb.Auth.redeem_grant/3` consumes it atomically to prevent replay/race attacks.
5. **Strict CSP & headers:**
   - `Content-Security-Policy` allows only `'self'` scripts plus `'wasm-unsafe-eval'` for local WASM instantiation (no `'unsafe-inline'`, no `'unsafe-eval'`), `frame-ancestors 'none'`, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `Cache-Control: no-store`.

## Consequences

- Protects loopback deployments against CSRF, CSWSH, DNS rebinding, clickjacking, and grant replay from M0 onward.
- Network/HTTPS deployment remains disabled by default until M4 security acceptance.

Operator sessions expire after 7 days (`RexWeb.Config.default_operator_session_ttl_seconds/0`). Expiry and logout revoke terminal sockets, active loopback forwards, and staged downloads, and deliver a control-only message to active LiveViews. Each mutation rechecks the auth session, and terminal input, paste and resize recheck the active writer lease.

Only downloading and ready transfers can be cancelled. Redeeming a single-use token notifies the initiating LiveView and transfers responsibility for staged file cleanup to the download controller.
