import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { Ghostty } from "ghostty-web";

test("reflowing styled lines during resize leaves unused cells blank", async () => {
  const wasm = await readFile(new URL("../../../priv/static/wasm/ghostty-web-vt.wasm", import.meta.url));
  const { instance } = await WebAssembly.instantiate(wasm, { env: { log() {} } });
  const terminal = new Ghostty(instance).createTerminal(114, 50);

  try {
    const text = Array.from({ length: 112 }, (_, column) => String.fromCharCode(65 + column % 26));
    terminal.write("\x1b[2J\x1b[H");
    for (let row = 0; row < 4; row++) {
      // Distinct colors exercise allocation and reuse of styled terminal pages.
      const styled = text.map((char, column) =>
        `\x1b[38;2;${column + row};${40 + column % 63};${20 + row}m${char}`
      );
      terminal.write(styled.join("") + "\x1b[0m\r\n");
    }

    terminal.update();
    terminal.getViewport();
    terminal.resize(80, 32);
    terminal.update();
    const viewport = terminal.getViewport();

    const wrapped = [text.slice(0, 80).join(""), text.slice(80).join("")];
    for (let row = 0; row < 32; row++) {
      const expected = row < 8 ? wrapped[row % 2] : "";
      const actual = viewport.slice(row * 80, (row + 1) * 80).map(cell => cell.codepoint);
      const expectedCells = Array.from({ length: 80 }, (_, column) =>
        expected.charCodeAt(column) || 0
      );
      assert.deepEqual(actual, expectedCells, `row ${row}`);
    }
  } finally {
    terminal.free();
  }
});
