# Terminal bundle third-party notices

- Ghostty’s libghostty-vt WASM is MIT licensed. Its pinned source release declares the linked and build-only dependencies in [ghostty-dependencies.json](ghostty-dependencies.json). This directory includes the upstream Ghostty and linked dependency license texts, using the BSD-3-Clause option for Highway and MIT options for simdutf and Wuffs. The manifest covers libghostty-vt across targets. It does not establish that each linked dependency contributes code to the WASM build.
- `ghostty-web` 0.4.0 (Coder's WebAssembly terminal renderer built on `libghostty-vt`) is MIT licensed; see [ghostty-web.LICENSE](ghostty-web.LICENSE).
- These files are packaged under `priv/notices` in the RexWeb release. See [ADR 0006](../../docs/adr/0006-ghostty-web-renderer.md) and the [WASM provenance record](../../docs/ghostty-wasm.md) for source and artifact verification.
