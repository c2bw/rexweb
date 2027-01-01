# Ghostty WASM provenance

## Browser renderer

The self-hosted `ghostty-web-vt.wasm` uses the WASM interface from `ghostty-web` 0.4.0 (commit `9e4e126d89ac3537d2b2ebec075849851566de9f`) and its Ghostty submodule (commit `5714ed07a1012573261b7b7e3ed2add9c1504496`). It includes a [small backport](../scripts/patches/ghostty-wasm-zero-page-buffers.patch) that zeroes terminal page buffers before initialization. Zig's WebAssembly allocator can reuse nonzero memory. The original release build assumed that the allocator returned zeroed pages, so stale cells could reappear during reflow. [Upstream fix](https://github.com/ghostty-org/ghostty/commit/420de124f04aa322bf250098cc62d7195db94bfd)

A [second backport](../scripts/patches/ghostty-wasm-reflow-cursor.patch) keeps the cursor behind its text when a resize reflows the lines. The original code limited the cursor's column by the length of the row above it, so text typed after a resize could appear on top of a prompt. The patch follows `reflowRow` of the Ghostty revision that the snapshot decoder below is pinned to.

The patched artifact's SHA-256 is `3b5b3d559fbda4e4de308cb27d1c326541d462f39f0051b95c6a00c0d02ad2b6`. To reproduce it with Zig 0.15.2, run from the RexWeb root. The final command compares the build with the shipped bytes.

```sh
renderer_build_dir=$(mktemp -d)
git clone --branch v0.4.0 --depth 1 https://github.com/coder/ghostty-web.git "$renderer_build_dir"
test "$(git -C "$renderer_build_dir" rev-parse HEAD)" = 9e4e126d89ac3537d2b2ebec075849851566de9f
git -C "$renderer_build_dir" submodule update --init --depth 1 ghostty
git -C "$renderer_build_dir/ghostty" apply "$renderer_build_dir/patches/ghostty-wasm-api.patch" "$PWD/scripts/patches/ghostty-wasm-zero-page-buffers.patch" "$PWD/scripts/patches/ghostty-wasm-reflow-cursor.patch"
(cd "$renderer_build_dir/ghostty" && zig build lib-vt -Dtarget=wasm32-freestanding -Doptimize=ReleaseSmall)
cmp "$renderer_build_dir/ghostty/zig-out/bin/ghostty-vt.wasm" priv/static/wasm/ghostty-web-vt.wasm
```

## Snapshot decoder

The vendored `ghostty-vt-small.wasm` is byte-for-byte identical to the Ghostty tip artifact served for commit `90c60853de95b1131cb560f443e429b22950bf1f`. The binary identifies itself as libghostty-vt `1.1.1-dev+90c6085`. It has no WebAssembly host imports and the browser build requires SIMD. The approved SHA-256 is `058b8abc648d43e01bcdbc6e97d26bf11b5b32ea30400d72527eede6ded95732`. [Pinned artifact](https://tip.files.ghostty.org/90c60853de95b1131cb560f443e429b22950bf1f/ghostty-vt-small.wasm) · [Pinned source revision](https://github.com/ghostty-org/ghostty/commit/90c60853de95b1131cb560f443e429b22950bf1f)

```sh
node scripts/ghostty-wasm.mjs verify
node scripts/ghostty-wasm.mjs fetch /tmp/rexweb-ghostty-vt-small.wasm
cmp /tmp/rexweb-ghostty-vt-small.wasm priv/static/wasm/ghostty-vt-small.wasm
```

The fetch command writes a new file only after checking the hash. CI, the browser runner and the production release smoke check the pinned bytes. The browser also verifies SHA-256 using fetch integrity before instantiation, and shows a terminal error if verification fails. An incompatible snapshot version is rejected by the Phoenix stream parser and the browser decoder is tested separately with an incompatible synthetic snapshot. The application serves the packaged WASM from its own origin.

The upstream workflow uses the commit's Nix development shell and builds with `zig build -Demit-lib-vt -Dtarget=wasm32-freestanding -Doptimize=ReleaseSmall`. It then runs Binaryen `wasm-opt -O3` with the six feature flags in the pinned workflow. Independent bit-for-bit rebuild remains pending. The revision-specific official binary was independently retrieved and compared, and availability of that upstream archive is an ongoing dependency of retrieval. [Upstream build workflow](https://github.com/ghostty-org/ghostty/blob/90c60853de95b1131cb560f443e429b22950bf1f/.github/workflows/release-tip.yml#L514) · [Pinned Nix lock](https://github.com/ghostty-org/ghostty/blob/90c60853de95b1131cb560f443e429b22950bf1f/flake.lock) · [Third-party notices](../priv/notices/README.md)
