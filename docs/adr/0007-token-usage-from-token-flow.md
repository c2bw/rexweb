# ADR 0007: Token Usage from token_flow

- **Status:** Accepted (2026-12-28)

## Context

Operators want to see how many tokens the coding harnesses (Claude, Codex, AGY, Pi) use on their Rex hosts, now and over time. The harnesses write their counts to files in the home of the user who runs them, each in its own format, and those formats change. RexWeb reaches hosts for terminals over local sockets, bridges and SSH tunnels, but has no business reading a user's session files, which also hold conversations.

## Decision

1. **A separate service per host, over HTTP.** token_flow runs on each host, reads the files there, keeps the history and serves only counts. RexWeb asks it over HTTP with an access token. RexWeb does not read the files over SSH.
2. **Settings apart from the host revision.** The URL and token of a host are stored beside its profile, not in it. Changing them does not retire tunnels, terminal grants or sessions.
3. **An encrypted token in SQLite.** A typed token is stored with AES-256-GCM under a key derived from `SECRET_KEY_BASE`. The hosts config file names a token file instead, and nothing of it is stored.
4. **Server-side polling.** One service in RexWeb asks all hosts and shares the answers with every tab. The browser never contacts token_flow and never gets a saved token.

## Consequences

- Each host needs one more service, set up and updated on its own, and reachable from the RexWeb server. SSH tunnels that RexWeb makes for terminals don't carry it.
- A new harness or file format is a change to token_flow. RexWeb shows harnesses that it doesn't know under the name it gets.
- History lives with each host. A host that can't be reached has no numbers until it answers again, and the drawer says so.
- The database now holds a secret. After a change of `SECRET_KEY_BASE`, tokens must be entered again. The encryption doesn't protect against a compromised server.
- Over plain `http://` the token travels unencrypted, so other machines need HTTPS or a trusted network.
- RexWeb asks every configured host also while no browser is open.
