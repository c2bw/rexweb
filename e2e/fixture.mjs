import { readFile, writeFile } from "node:fs/promises";
import assert from "node:assert/strict";

export async function makeSnapshot(destination, alternate = true) {
  const wasm = await readFile(new URL("../priv/static/wasm/ghostty-vt-small.wasm", import.meta.url));
  const { instance: { exports: abi } } = await WebAssembly.instantiate(wasm);
  const terminalSlot = abi.ghostty_wasm_alloc_opaque();
  assert.equal(abi.ghostty_terminal_new(0, terminalSlot, 80, 24), 0);
  const terminal = abi.ghostty_wasm_take_opaque(terminalSlot);
  const content = Buffer.from(`${alternate ? "\x1b[?1049h" : ""}\x1b[3;5H\x1b[32mM6_SNAPSHOT 日本語\x1b[0m\x1b[6;8H`);
  const input = abi.ghostty_wasm_alloc(content.length);
  new Uint8Array(abi.memory.buffer).set(content, input);
  abi.ghostty_terminal_vt_write(terminal, input, content.length);
  const pointer = abi.ghostty_wasm_alloc(4);
  const length = abi.ghostty_wasm_alloc(4);
  assert.equal(abi.ghostty_snapshot_encode_alloc(terminal, 0, pointer, length), 0);
  const memory = new DataView(abi.memory.buffer);
  await writeFile(destination, new Uint8Array(
    abi.memory.buffer, memory.getUint32(pointer, true), memory.getUint32(length, true),
  ));
}
