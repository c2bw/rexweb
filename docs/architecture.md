# RexWeb Architecture

RexWeb is a single-node Phoenix LiveView application (`:rex_web`) that acts as an authenticated graphical client for local or bridged Rex servers via the published Elixir SDK `rex_ex` (`~> 0.1.3`).

## Control Plane vs. Data Plane

```text
Browser
  ├─ LiveView UI (sessions, tabs, recursive splits, program status, preferences)
  │    └─ /live WebSocket ──► RexWebWeb.WorkspaceLive
  │                              └─ RexWeb.WorkspaceController (dedicated RexEx control client)
  │                                   └─ RexEx.Events.subscribe_session/3 + Sessions/Windows/Blocks
  │
  └─ Per-pane TerminalHook (phx-update="ignore", ghostty-web 0.4.0 + ghostty-vt-small.wasm)
       └─ /ws/terminal (rexweb.terminal.v1) ──► RexWebWeb.Sockets.TerminalSocket (WebSock)
                                                  └─ RexWeb.TerminalBridge (dedicated RexEx client)
                                                       └─ RexEx.Terminals.subscribe_stream/3
                                                            └─ RexWeb.TerminalStreamParser
```

### Core Architectural Invariants

1. **Strict public `RexEx` boundary:** All Rex interactions go through `RexWeb.RexBackend` (`RexWeb.RexBackend.SDK` in prod/dev, `RexWeb.RexBackend.Fake` in ExUnit). Private `RexEx` modules are never called.
2. **Zero terminal bytes in LiveView:** Terminal snapshots (`GHOSTSNP` v1) and live VT streams travel exclusively over `/ws/terminal` as binary WebSocket frames into `phx-update="ignore"` DOM containers.
3. **Dedicated `RexEx` client per terminal attachment:** Guarantees fresh `starts_at: :beginning` snapshots on attach/reload and isolated focus/size ownership. Closing the browser or restarting Phoenix tears down `TerminalBridge` and its `RexEx` client without ever destroying borrowed Rex sessions.
4. **Authoritative server state:** `WorkspaceController` subscribes via `RexEx.Events.subscribe_session/3` with watermark sequence tracking, reconciles mutations from `session.view`, and automatically resyncs on event gaps.
5. **End-to-end backpressure:** `TerminalBridge` releases `RexEx.Terminals.ack_stream/2` credit only after `ghostty-web` completes its `term.write(bytes, callback)` and sends `{"type":"ack","seq":"..."}`. Slow consumers or ack timeouts close explicitly instead of silently dropping bytes.
6. **Recovery and input lifetimes.** Fresh grants fence every terminal reconnection. Rex sessions and layouts are rediscovered through the SDK. The browser never replays input after a connection loss.
7. **Authoritative PTY query handling:** Rex's server-side `libghostty-vt` answers PTY capability queries (`DA1/DA2/DA3`, `DSR/CPR`, `OSC 4/10/11/12/52`, `DECRQM`, `XTVERSION`, `DECRQSS`, `XTGETTCAP`); `ghostty-web` query replies are suppressed during hydration and drained via `wasmTerm.readResponse()` in `TerminalHook` to prevent duplicate responses leaking into shells.

## Token Usage

Optional, and apart from both planes above: token_flow is a separate service on a host, reached over HTTP ([ADR 0007](adr/0007-token-usage-from-token-flow.md)).

- **Settings** (`RexWeb.TokenUsage.Settings`, `SettingsStore`, `Secret`): a URL and token per host, kept by `HostRegistry` apart from the host profile, so changing them doesn't advance its revision.
- **Client** (`Client`, `Now`, `Usage`): one checked request with a deadline and size limits.
- **Service** (`Service`, `Scheduler`): asks `/v1/now` of every enabled host every 10 seconds, at most four requests at a time and less often after failures, and `/v1/usage` only while a drawer watches a timeframe. All tabs share the answers over `Phoenix.PubSub`.
- **Summary and views** (`Summary`, `Chart`, `Format`, `WorkspaceLive.TokenUsageRate` and `TokenUsagePanel`): sums the hosts, counting one URL once, and draws the top bar button and the drawer.

`TokenUsage.Keeper` is the application's last child and runs the service under a supervisor of its own. The application's supervisor restarts what comes after a crashed child and gives up after repeated crashes, which would end terminals and the web server. So the service starts last, and its crashes stay below the keeper, which starts it again a minute after its supervisor gave up.

See also:
- [Terminal Protocol & Verification](terminal-protocol.md)
- [Terminal Fidelity Roadmap](terminal-fidelity-roadmap.md)
- [ADRs 0001–0006](adr/0006-ghostty-web-renderer.md)
- [ADR 0007: Token usage from token_flow](adr/0007-token-usage-from-token-flow.md)
