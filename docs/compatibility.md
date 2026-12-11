# RexWeb Compatibility Matrix & Scope (`v0.1.0`)

## Verified Baseline Environments

| Component | Verified Version | Status |
| --- | --- | --- |
| Host OS | Ubuntu Linux (`x86_64`) | Verified live |
| Erlang / Elixir | Erlang/OTP 29, Elixir 1.20.2 (CI matrix floor: Elixir 1.18.6 / OTP 27) | Verified |
| Rex Server | `rex 1.0.1` (`fd6318a2`, API revision `31`) | Verified live |
| RexEx SDK | `rex_ex 0.1.2` (Hex.pm) | Verified live |
| Browser Renderer | `ghostty-web 0.4.0` (`libghostty-vt` WASM, MIT, `423 KiB`, SRI + SHA-256 verified on localhost, HTTPS, and plain-HTTP LAN) + local `BufferSearch` | Verified live |
| Snapshot Decoder | `ghostty-vt-small.wasm` (`libghostty-vt 1.1.1-dev+90c6085`, MIT, `855 KiB`, SRI + SHA-256 verified) | Verified live |
| Desktop Browsers | Chromium / Chrome (automated offline + live E2E); Firefox & WebKit (offline/live matrix) | Chromium verified live |
| Mobile Viewports | Chromium `390×844` responsive E2E (zero overflow, slide-over drawer, 40px touch toolbar) | Viewport verified; real iOS/Android beta target |
| Fullscreen TUIs | `vim 9.1`, `htop 3.4.1`, nested `tmux` | Verified live |

## Remote Transport & Local Bridge Distinction

- **Local Unix sockets (`:local_unix`):** Verified live against single and dual isolated Rex `1.0.1` instances.
- **Managed OpenSSH Unix-to-Unix bridges (`:ssh` via `RexWeb.SSH.Manager` + `RexEx.Endpoint.bridge/3` with `data: true`):** Verified live against isolated OpenSSH `10.2p1` `sshd` + isolated Rex `1.0.1` (`test/rex_web/live_rex_integration_test.exs`) for explicit first-connection host-key approval, independent Rex `host_id` pinning, full `GHOSTSNP` v1 streaming, tunnel disconnect/reconnect preserving Rex sessions, changed-key fail-closed + trust reset, Rex `host_id` mismatch refusal, and unauthorized-key rejection. Cross-machine multi-host SSH deployments over physical LAN/WAN links should be validated in your target environment.
- **Caller-managed SSH / forwarded Unix bridge (`:bridge` via `RexEx.Endpoint.bridge/3` with `data: true`):** Contract-verified live on Linux loopback for control, GHOSTSNP streaming, readiness (`RexEx.Server.readiness/2`), and host-ID mismatch rejection.
- **Production Linux `amd64` & `arm64` containers (`Dockerfile`):** Verified in CI across `ubuntu-24.04` (`linux/amd64`) and `ubuntu-24.04-arm` (`linux/arm64`) (`--read-only`, `--cap-drop=ALL`, unprivileged `uid=10001`, `REXWEB_NO_LOCAL_HOST=1`, graceful `SIGTERM`, and SQLite persistence across restarts). Published as multi-arch OCI manifests to GHCR on `v*` tags via `.github/workflows/release-container.yml`.
- **Native remote schemes (`https://`, Tailscale/pairing):** Explicitly disabled per [ADR 0005](adr/0005-remote-transport-and-host-trust.md) until upstream `rex_ex` supports authenticated remote control+data channel affinity.

## Terminal Renderer Limitations

- **Active-screen-only hydration on fresh mid-TUI reattach:** When opening a fresh browser attachment while Vim or another alternate-screen TUI is already running, the pinned `libghostty-vt` formatter restores the active alternate screen and cursor accurately, but prior primary-screen scrollback after exiting the TUI is not included in the formatted VT stream. Keeping an existing browser attachment open preserves primary-screen contents across TUI entry and exit.
- **Raw non-UTF-8 input:** Legacy non-UTF-8 terminal mouse encodings remain unsupported (`rex_ex` sends UTF-8 terminal input).
- **Non-terminal Rex blocks:** Rendered as safe read-only placeholders and preserved intact on Rex.

## Explicitly Deferred / Unsupported in `v0.1.0`

- Multi-tenant / multi-user isolation and unauthenticated public-internet exposure
- Native Windows Rex server backend
- File uploads (`:uploads_blocked_in_sdk` pending safe no-overwrite SDK API)
- Reverse port forwarding and same-origin iframe previews
- Native client action registration (reply & dispatch wired via `RexEx.Clients.reply/3`, server-side client action advertisement still awaits upstream SDK support)
- Certified physical iOS Safari, Android Chrome, stock macOS Safari, and Windows Edge testing

## Verification Reports

See [M6 verification](m6-verification.md), [M7 verification](m7-verification.md), [Conformance Report](m8-m25-conformance-report.md), [Native Client Parity Inventory](native-client-parity.md), and [Pinned Ghostty Artifact](ghostty-wasm.md).
