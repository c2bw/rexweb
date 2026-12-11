import { createHash } from "node:crypto";
import { readFile, writeFile } from "node:fs/promises";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { GHOSTTY_WASM_INTEGRITY } from "../assets/js/terminal/ghostty_snapshot.js";

const revision = "90c60853de95b1131cb560f443e429b22950bf1f";
const checksum = Buffer.from(GHOSTTY_WASM_INTEGRITY.slice("sha256-".length), "base64").toString("hex");
const vendored = new URL("../priv/static/wasm/ghostty-vt-small.wasm", import.meta.url);

export function checkWasm(bytes) {
  const actual = createHash("sha256").update(bytes).digest("hex");
  if (actual !== checksum) throw new Error(`Ghostty WASM SHA-256 mismatch: ${actual}`);
  const wasm = new WebAssembly.Module(bytes);
  if (WebAssembly.Module.imports(wasm).length !== 0) throw new Error("Unexpected Ghostty WASM imports");
}

export async function verifyWasm(file = vendored) {
  checkWasm(await readFile(file));
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const [action = "verify", destination] = process.argv.slice(2);
  if (action === "verify") {
    await verifyWasm(destination);
  } else if (action === "fetch" && destination) {
    const response = await fetch(`https://tip.files.ghostty.org/${revision}/ghostty-vt-small.wasm`, {
      signal: AbortSignal.timeout(30_000),
    });
    if (!response.ok) throw new Error(`Ghostty download HTTP ${response.status}`);
    const bytes = Buffer.from(await response.arrayBuffer());
    checkWasm(bytes);
    await writeFile(resolve(destination), bytes, { flag: "wx" });
  } else {
    throw new Error("Usage: node scripts/ghostty-wasm.mjs verify [file] | fetch <new-file>");
  }
  console.log(`Ghostty WASM verified (${revision})`);
}
