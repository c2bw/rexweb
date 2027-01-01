import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { Ghostty } from "ghostty-web";

async function createTerminal(cols, rows) {
  const wasm = await readFile(new URL("../../../priv/static/wasm/ghostty-web-vt.wasm", import.meta.url));
  const { instance } = await WebAssembly.instantiate(wasm, { env: { log() {} } });
  return new Ghostty(instance).createTerminal(cols, rows);
}

test("reflowing styled lines during resize leaves unused cells blank", async () => {
  const terminal = await createTerminal(114, 50);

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

// A program that waits for an answer doesn't redraw its question after a resize, so a
// cursor that moved would put the answer on top of it.
for (const { name, above, question, cols, cursor, lines } of [
  {
    name: "below a long line",
    above: 45, question: "Overwrite the file? [y/N] ", cols: 62, cursor: [26, 1],
    lines: ["x".repeat(45), "Overwrite the file? [y/N] y"],
  },
  {
    name: "in a question that wraps",
    above: 5, question: "q".repeat(45) + "? ", cols: 40, cursor: [7, 2],
    lines: ["xxxxx", "q".repeat(40), "qqqqq? y"],
  },
  {
    name: "below a long line in a wider pane",
    above: 78, question: "Continue? ", cols: 84, cursor: [10, 1],
    lines: ["x".repeat(78), "Continue? y"],
  },
]) {
  test(`resize keeps the cursor behind the text ${name}`, async () => {
    const terminal = await createTerminal(80, 24);
    try {
      terminal.write(`${"x".repeat(above)}\r\n${question}`);
      terminal.resize(cols, 24);
      const { x, y } = terminal.getCursor();
      assert.deepEqual([x, y], cursor);

      terminal.write("y");
      terminal.update();
      const text = lines.map((_, row) => terminal.getLine(row)
        .map((cell) => String.fromCodePoint(cell.codepoint || 32)).join("").trimEnd());
      assert.deepEqual(text, lines);
    } finally {
      terminal.free();
    }
  });
}
