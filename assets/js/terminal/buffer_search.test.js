import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import crypto from "node:crypto";
import { BufferSearch } from "./buffer_search.js";
import { GHOSTTY_WEB_WASM_SHA256, GHOSTTY_WEB_WASM_INTEGRITY } from "./ghostty_web_loader.js";

function makeFakeTerm(lines, rows = 4) {
  let selected = null;
  let viewportY = 0;
  return {
    rows,
    buffer: {
      active: {
        length: lines.length,
        getLine: (y) => (lines[y] !== undefined ? { translateToString: () => lines[y] } : null),
      },
    },
    getViewportY: () => viewportY,
    scrollLines: (delta) => {
      viewportY = Math.max(0, viewportY - delta);
    },
    select: (col, row, len) => {
      selected = { col, row, len };
    },
    clearSelection: () => {
      selected = null;
    },
    getSelected: () => selected,
  };
}

test("BufferSearch finds next/previous matches case-insensitively and wraps around", () => {
  const term = makeFakeTerm([
    "alpha one",
    "beta ALPHA two",
    "gamma three",
    "alpha four",
  ]);
  const search = new BufferSearch(term);

  assert.equal(search.findNext("alpha"), true);
  assert.deepEqual(term.getSelected(), { col: 0, row: 0, len: 5 });

  assert.equal(search.findNext("alpha"), true);
  assert.deepEqual(term.getSelected(), { col: 5, row: 1, len: 5 });

  assert.equal(search.findPrevious("alpha"), true);
  assert.deepEqual(term.getSelected(), { col: 0, row: 0, len: 5 });

  assert.equal(search.findNext("missing"), false);
  assert.equal(term.getSelected(), null);

  search.clearDecorations();
  assert.equal(term.getSelected(), null);
});

test("pinned priv/static/wasm/ghostty-web-vt.wasm matches expected SHA-256 and SRI integrity", () => {
  const wasmBytes = fs.readFileSync("../priv/static/wasm/ghostty-web-vt.wasm");
  const digest = crypto.createHash("sha256").update(wasmBytes).digest("hex");
  const sri = "sha256-" + crypto.createHash("sha256").update(wasmBytes).digest("base64");
  assert.equal(digest, GHOSTTY_WEB_WASM_SHA256);
  assert.equal(sri, GHOSTTY_WEB_WASM_INTEGRITY);
});
