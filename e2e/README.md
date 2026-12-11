# RexWeb browser verification

Run these commands from the repository root with Node 22 and a supported Elixir/OTP pair. CI uses Ubuntu 24.04 with Elixir 1.18.6/OTP 27 and 1.20.2/OTP 29.

```sh
mix deps.get
npm --prefix assets ci
assets/node_modules/.bin/playwright install --with-deps chromium firefox webkit
MIX_ENV=test mix assets.setup
MIX_ENV=test mix assets.build
node e2e/run.mjs offline
```

On an already provisioned runner, omit `--with-deps` to install only the pinned browser binaries. Add `--project=chromium`, `--project=firefox`, or `--project=webkit` to select an engine. The offline suite uses Phoenix's real HTTP, LiveView and terminal WebSockets with a deterministic test-only Rex backend. A separate Playwright case replaces the terminal socket to test an incompatible snapshot. Both use the production browser hook and renderer. Runs use random loopback ports and throwaway credentials. Playwright traces, screenshots, and videos are off. Failure reports and synthetic fixtures may appear under `tmp/playwright`.

## Live Rex

Use a runner that is authorized to run a disposable Rex instance and has the Rex 1.0.1 CLI installed. Vim or Neovim, htop, tmux and Python 3 for the PTY input probe are optional and reported as skips if missing. The first command prepares the same assets as the offline suite.

```sh
MIX_ENV=test mix assets.build
REXWEB_LIVE=1 node e2e/run.mjs live
REXWEB_TEST_CHROME=1 REXWEB_LIVE=1 node e2e/run.mjs live --project=chrome
```

Set `REXWEB_REX_BIN` to the authorized executable if it is outside PATH. The harness requires an unset `REXWEB_REX_SOCKET`. It owns the temporary Unix socket, config, state, home and server process. The CLI uses the explicit socket with autostart disabled. Disposable sessions have a random run prefix and per-browser names. Rex starts without restore, extra listeners or filesystem blocks. The runner stops only the processes it launches and removes its temporary directory. The ExUnit tagged test and live Playwright tests run in sequence against that isolated Rex server. Browser closure tests reopen the same session and verify its shell PID.

The manual GitHub workflow targets an authorized Linux runner labeled `rexweb-isolated`. Provision browser libraries, Rex and its required permissions or license on that runner, then set `REXWEB_RUNNER_LIVE_AUTHORIZED=1` in the runner environment. Use the main branch to dispatch. The workflow records a skip if authorization or the binary is absent. Both modes use synthetic data.

## Production release

```sh
MIX_ENV=prod mix deps.get --only prod
MIX_ENV=prod mix assets.setup
MIX_ENV=prod mix assets.deploy
MIX_ENV=prod mix release
node e2e/run.mjs release
```

The smoke boots the compiled release with distribution disabled and generated local configuration. It checks HTTP readiness at `/login`, the CSP, the served WASM hash and MIME type, login/logout, an authenticated LiveView join, and upgrade gating on `/ws/terminal`. It uses a deliberately absent Rex socket. Use live mode for successful real terminal attachment. Playwright WebKit supplies engine coverage. Safari and Edge require their own platform runs.

## Recovery and capacity checks

Run the restart workflow separately with Chromium. The harness stops and restarts its own Phoenix and Rex processes. The disposable Rex instance starts without restore. One check preserves the shell through a Phoenix restart and the other verifies fallback after a Rex restart removes the old session.

```sh
REXWEB_E2E_RESTARTS=1 REXWEB_LIVE=1 node e2e/run.mjs live
REXWEB_E2E_BENCHMARK=1 node e2e/run.mjs offline
```

The benchmark uses a deterministic loopback backend. It records startup, key echo, frame-to-ACK latency, server memory, process and bridge counts, bridge mailbox depth and cleanup across 100 reattachments. It uses synthetic output and reports only aggregate timing and resource counts.
