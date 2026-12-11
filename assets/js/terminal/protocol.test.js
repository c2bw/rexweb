import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

import {
  FRAME_OUTPUT,
  FRAME_SNAPSHOT,
  decodeBinaryFrame,
  concatUint8Arrays,
  parseControlMessage,
  parseSequence,
} from "./protocol.js";
import { decodeGhosttySnapshotToVT } from "./ghostty_snapshot.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const wasmPath = path.resolve(__dirname, "../../../priv/static/wasm/ghostty-vt-small.wasm");

test("decodeBinaryFrame decodes 64-bit unsigned BigInt sequence without precision loss", () => {
  const seq = 17369438793951683789n;
  const payload = new TextEncoder().encode("hello");
  const buf = new ArrayBuffer(9 + payload.byteLength);
  const dv = new DataView(buf);
  dv.setUint8(0, FRAME_OUTPUT);
  dv.setBigUint64(1, seq, false);
  new Uint8Array(buf, 9).set(payload);

  const decoded = decodeBinaryFrame(buf);
  assert.equal(decoded.frameType, FRAME_OUTPUT);
  assert.equal(decoded.seq, seq);
  assert.equal(new TextDecoder().decode(decoded.payload), "hello");
});

test("decodeBinaryFrame rejects truncated or unknown frame types", () => {
  assert.throws(() => decodeBinaryFrame(new ArrayBuffer(5)), /Truncated/);

  const buf = new ArrayBuffer(10);
  new DataView(buf).setUint8(0, 0x99);
  assert.throws(() => decodeBinaryFrame(buf), /Unknown binary frame type/);
});

test("concatUint8Arrays merges chunks cleanly", () => {
  const a = new Uint8Array([1, 2]);
  const b = new Uint8Array([3, 4, 5]);
  const merged = concatUint8Arrays([a, b], 5);
  assert.deepEqual(Array.from(merged), [1, 2, 3, 4, 5]);
});

test("parseControlMessage validates JSON objects with string type", () => {
  assert.deepEqual(parseControlMessage('{"type":"ready","cols":80}'), { type: "ready", cols: 80 });
  assert.equal(parseControlMessage("not json"), null);
  assert.equal(parseControlMessage('{"cols":80}'), null);
});

test("decodeGhosttySnapshotToVT round-trips a live libghostty-vt terminal snapshot", async () => {
  const wasmBytes = fs.readFileSync(wasmPath);
  const { instance } = await WebAssembly.instantiate(wasmBytes, {});
  const ex = instance.exports;
  const mem = () => new Uint8Array(ex.memory.buffer);
  const dv = () => new DataView(ex.memory.buffer);

  // Create a synthetic terminal in WASM, write colored text + Unicode, encode to GHOSTSNP
  const termSlot = ex.ghostty_wasm_alloc_opaque();
  assert.equal(ex.ghostty_terminal_new(0, termSlot, 80, 24), 0);
  const term = ex.ghostty_wasm_take_opaque(termSlot);

  const sample = new TextEncoder().encode("HELLO_SYNTHETIC \x1b[32mGREEN\x1b[0m 日本語\r\n");
  const samplePtr = ex.ghostty_wasm_alloc(sample.length);
  mem().set(sample, samplePtr);
  ex.ghostty_terminal_vt_write(term, samplePtr, sample.length);

  const encBufSlot = ex.ghostty_wasm_alloc(4);
  const encLenSlot = ex.ghostty_wasm_alloc(4);
  assert.equal(ex.ghostty_snapshot_encode_alloc(term, 0, encBufSlot, encLenSlot), 0);
  const encPtr = dv().getUint32(encBufSlot, true);
  const encLen = dv().getUint32(encLenSlot, true);
  const snapBytes = mem().slice(encPtr, encPtr + encLen);

  // Verify GHOSTSNP magic
  assert.equal(new TextDecoder().decode(snapBytes.slice(0, 8)), "GHOSTSNP");

  ex.ghostty_free(0, encPtr, encLen);
  ex.ghostty_terminal_free(term);
  ex.ghostty_wasm_free(encBufSlot, 4);
  ex.ghostty_wasm_free(encLenSlot, 4);
  ex.ghostty_wasm_free(samplePtr, sample.length);
  ex.ghostty_wasm_free_opaque(termSlot);

  // Decode using our production browser adapter
  const decoded = await decodeGhosttySnapshotToVT(snapBytes, ex);
  assert.equal(decoded.cols, 80);
  assert.equal(decoded.rows, 24);
  assert.equal(decoded.activeScreen, 0);
  const vtText = new TextDecoder().decode(decoded.vtBytes);
  assert.match(vtText, /HELLO_SYNTHETIC/);
  assert.match(vtText, /GREEN/);
  assert.match(vtText, /日本語/);

  // The formatter accepts the framed snapshot above. Ghostty rejects a modified record payload.
  const corrupted = snapBytes.slice();
  corrupted[20] ^= 1;
  await assert.rejects(decodeGhosttySnapshotToVT(corrupted, ex), /snapshot_decoder/);
});

test("parseSequence accepts only canonical nonzero uint64 strings", () => {
  assert.equal(parseSequence("18446744073709551615"), (1n << 64n) - 1n);
  for (const invalid of ["18446744073709551616", "01", "0", "1.5", "+2", "2e9", 1, null]) {
    assert.equal(parseSequence(invalid), null);
  }
});
