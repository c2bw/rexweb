/**
 * Self-hosted, integrity-verified loader for ghostty-web's libghostty-vt WASM.
 *
 * Uses native Subresource Integrity (`fetch(..., { integrity })`) so WASM
 * verification works on both HTTPS/localhost and plain HTTP LAN origins
 * (where `crypto.subtle` is undefined), and avoids ghostty-web's default
 * `data:application/wasm;base64,...` fetch to preserve RexWeb's strict CSP.
 */

import { Ghostty } from "ghostty-web";

export const GHOSTTY_WEB_WASM_URL = "/wasm/ghostty-web-vt.wasm";
export const GHOSTTY_WEB_WASM_SHA256 =
  "3b5b3d559fbda4e4de308cb27d1c326541d462f39f0051b95c6a00c0d02ad2b6";
export const GHOSTTY_WEB_WASM_INTEGRITY =
  "sha256-O1s9VZ+9pOTeMIyyfRwyZUHUYvOfAFG5XGoAwNAq0rY=";

let modulePromise = null;

async function sha256HexIfAvailable(buffer) {
  const subtle = globalThis.crypto?.subtle;
  if (!subtle || typeof subtle.digest !== "function") return null;
  const digest = await subtle.digest("SHA-256", buffer);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

export async function loadGhosttyWeb(wasmUrl = GHOSTTY_WEB_WASM_URL) {
  if (!modulePromise) {
    modulePromise = (async () => {
      const response = await fetch(wasmUrl, {
        credentials: "same-origin",
        integrity: GHOSTTY_WEB_WASM_INTEGRITY,
      }).catch(() => {
        throw new Error("ghostty-web WASM fetch or integrity check failed");
      });
      if (!response.ok) {
        throw new Error(`Failed to fetch ghostty-web WASM (${response.status})`);
      }

      const bytes = await response.arrayBuffer();
      const digest = await sha256HexIfAvailable(bytes);
      if (digest !== null && digest !== GHOSTTY_WEB_WASM_SHA256) {
        throw new Error(
          `ghostty-web WASM SHA-256 mismatch: expected ${GHOSTTY_WEB_WASM_SHA256}, got ${digest}`
        );
      }

      return WebAssembly.compile(bytes);
    })().catch((err) => {
      modulePromise = null;
      throw err;
    });
  }

  // Cache the verified code and give each pane its own WASM memory.
  const instance = await WebAssembly.instantiate(await modulePromise, {
    env: { log: () => {} },
  });
  return new Ghostty(instance);
}
