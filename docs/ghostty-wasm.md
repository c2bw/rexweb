# Ghostty WASM provenance

The vendored `ghostty-vt-small.wasm` is byte-for-byte identical to the Ghostty tip artifact served for commit `90c60853de95b1131cb560f443e429b22950bf1f`. The binary identifies itself as libghostty-vt `1.1.1-dev+90c6085`. It has no WebAssembly host imports and the browser build requires SIMD. The approved SHA-256 is `058b8abc648d43e01bcdbc6e97d26bf11b5b32ea30400d72527eede6ded95732`. [Pinned artifact](https://tip.files.ghostty.org/90c60853de95b1131cb560f443e429b22950bf1f/ghostty-vt-small.wasm) · [Pinned source revision](https://github.com/ghostty-org/ghostty/commit/90c60853de95b1131cb560f443e429b22950bf1f)

```sh
node scripts/ghostty-wasm.mjs verify
node scripts/ghostty-wasm.mjs fetch /tmp/rexweb-ghostty-vt-small.wasm
cmp /tmp/rexweb-ghostty-vt-small.wasm priv/static/wasm/ghostty-vt-small.wasm
```

The fetch command writes a new file only after checking the hash. CI, the browser runner and the production release smoke check the pinned bytes. The browser also verifies SHA-256 using fetch integrity before instantiation, and shows a terminal error if verification fails. An incompatible snapshot version is rejected by the Phoenix stream parser and the browser decoder is tested separately with an incompatible synthetic snapshot. The application serves the packaged WASM from its own origin.

The upstream workflow uses the commit's Nix development shell and builds with `zig build -Demit-lib-vt -Dtarget=wasm32-freestanding -Doptimize=ReleaseSmall`. It then runs Binaryen `wasm-opt -O3` with the six feature flags in the pinned workflow. Independent bit-for-bit rebuild remains pending. The revision-specific official binary was independently retrieved and compared, and availability of that upstream archive is an ongoing dependency of retrieval. [Upstream build workflow](https://github.com/ghostty-org/ghostty/blob/90c60853de95b1131cb560f443e429b22950bf1f/.github/workflows/release-tip.yml#L514) · [Pinned Nix lock](https://github.com/ghostty-org/ghostty/blob/90c60853de95b1131cb560f443e429b22950bf1f/flake.lock) · [Third-party notices](../priv/notices/README.md)
