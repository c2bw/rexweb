# Security Policy

## Scope

RexWeb is a single-operator, self-hosted browser client for local and SSH-bridged Rex servers. An authenticated terminal grants shell capabilities equivalent to the OS user account running Rex on the connected host.

## Supported Deployment

- Loopback (`127.0.0.1`) or an operator-controlled private HTTPS tunnel / SSH port forward.
- Public internet exposure and multi-tenant usage are **not supported** in v0.1.0.

## Stored Secrets and Outgoing Requests

The token_flow access tokens for token usage that are typed in the host form are stored in the SQLite database, encrypted with a key derived from `SECRET_KEY_BASE`. That protects a copied database or backup without the key, not a compromised server. Tokens from a `token_flow_token_file` are never stored. With token usage RexWeb also sends HTTP requests, with the token, to the addresses you enter. Over plain `http://` the token travels unencrypted.

## Reporting a Vulnerability

Please do not open public issues for security vulnerabilities. Report suspected vulnerabilities privately to the repository maintainer with reproduction steps and affected versions.

See [docs/security.md](docs/security.md) for the full threat model and implemented controls.
