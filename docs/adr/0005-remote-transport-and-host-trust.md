# ADR 0005: Remote Transport Hard Gate and Host Trust Model

- **Status:** Accepted (2026-12-11)
- **Milestone:** M13–M14 (`v0.1.0`)

## Context

RexWeb `v0.1.0` introduces multi-host profiles (`RexWeb.HostProfile`, `RexWeb.HostRegistry`) backed by `RexEx.Fleet` semantics for multiple independent local Unix-socket Rex instances.

M14 requires evaluating native remote Rex transport (SSH, Tailscale, device pairing) before enabling remote host profiles. Inspection of the pinned published SDK (`rex_ex 0.1.0`, `deps/rex_ex/docs/api-boundaries.md`, `fleet.md`, `files.md`, `forwarding.md`) establishes:

1. `RexEx.Endpoint.unix/1` is stable for local Unix sockets with verified control + data channel affinity.
2. `RexEx.Endpoint.bridge/2` is **experimental and control-only**; data-channel affinity for `rex.data.bytes.v1` terminal streams, file downloads, and port forwards over caller-managed bridges is unverified and deferred in `rex_ex 0.1.0`.
3. Native remote Rex authentication (SSH/Tailscale/pairing) is not exposed in `rex_ex 0.1.0`.

## Decision

1. **Multi-host local Unix fleets (M13) are enabled** via operator-configured `RexWeb.HostProfile` entries (server-side configuration only; socket paths are never exposed to the browser, and browser requests cannot specify arbitrary socket paths or URLs).
2. **Unified remote Rex host profiles (M14) remain explicitly gated/disabled** (`{:error, :remote_transport_blocked}`) until a published `rex_ex` release provides verified authenticated remote transport with control+data channel affinity and cryptographic host-identity verification.
3. **Supported remote access alternative:** Operators needing remote browser access to Rex on another machine should run RexWeb alongside Rex on that host (bound to `127.0.0.1`) and access RexWeb over a private authenticated HTTPS reverse proxy or SSH port forward (`ssh -L 4000:127.0.0.1:4000 ...`), as documented in `docs/deployment.md`.

## Update for `rex_ex 0.1.1` (2026-12-11)

- `rex_ex 0.1.1` adds opt-in `RexEx.Endpoint.bridge(path, expected_host_id, data: true)`, enabling caller-managed authenticated Unix bridge sockets (such as `ssh -L /private/bridge.sock:/path/to/rex.sock ...`) to carry both control and data channels (terminal streams, downloads, and loopback forwards) after verifying `expected_host_id` on the control channel.
- RexWeb now supports `:bridge` host profiles (`kind: :bridge`, requiring both `socket_path` and `expected_host_id`) via `RexWeb.HostProfile` and `RexWeb.HostRegistry.client_opts/1`, verified live against isolated Rex `1.0.1` (including fail-closed rejection on host-ID mismatch).
- Unmanaged network schemes (`ssh://`, `https://`, native Tailscale/pairing) remain rejected until natively supported by `rex_ex`.

## Update for `rex_ex 0.1.2` & Managed OpenSSH Bridges (`:ssh`)

- `rex_ex 0.1.2` retains verified `RexEx.Endpoint.bridge(path, expected_host_id, data: true)` support, and RexWeb now supports `:ssh` host profiles (`RexWeb.SSH.Manager`, `Tunnel`, `Trust`) that supervise non-interactive OpenSSH Unix-to-Unix socket forwards (`StrictHostKeyChecking=yes`, `BatchMode=yes`, `ExitOnForwardFailure=yes`, `IdentitiesOnly=yes`) with explicit first-connection SHA-256 host-key approval and independent Rex `host_id` pinning.
- Both SSH commands use `-F /dev/null` to ignore ambient SSH configuration. Only discovery sets `ClearAllForwardings=yes`. On the tunnel this option would also cancel the explicit `-L` bridge and cause a socket readiness timeout.
- Native unmanaged network transports (`https://`, Tailscale/pairing) remain rejected until natively supported by `rex_ex`.
- Each profile has an in-memory revision. Connection settings and trust resets
  advance it. SSH tunnels, terminal grants, and pending approvals use the revision
  that issued them. Rex identity pinning checks the revision in the same registry
  operation that saves the pin. A changed profile retires the old tunnel socket
  and dependent resources. SSH key scans and socket discovery use hard subprocess
  deadlines and cancel the subprocess group when setup is interrupted.

### Testing forwarding

The ordinary suite checks the effective configuration with OpenSSH `ssh -G` when available. Run `REXWEB_TEST_SSHD_IMAGE=<local-image> mix test test/rex_web/ssh_forward_test.exs` for a bidirectional socket check. This requires Python 3, Docker and a trusted local Debian image with OpenSSH server, PAM and /run/sshd. The fixture publishes a random loopback port and accepts a disposable public key with shell sessions disabled. The server sees a read-only temporary directory containing its own host key, the public key, configuration and a test socket. No Rex server is involved.
