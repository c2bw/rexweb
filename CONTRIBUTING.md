# Contributing to RexWeb

Please read [AGENTS.md](AGENTS.md) and [docs/architecture.md](docs/architecture.md) before making changes.

## Local Verification Checklist

```bash
mix deps.get
npm --prefix assets ci
MIX_ENV=test mix assets.setup
MIX_ENV=test mix assets.build
mix precommit
npm --prefix assets run test
```

## Browser and live integration

The [browser test guide](e2e/README.md) lists the pinned browser setup and production smoke commands. Run the offline suite with `node e2e/run.mjs offline`.

The default ExUnit run excludes `:live`. Use `REXWEB_LIVE=1 node e2e/run.mjs live` to create the isolated server and run the live suites. The harness provisions its own Unix socket and temporary Rex configuration.
