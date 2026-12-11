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
  "d6f0326f1874ad2ce9f289e3a4a0c5f3507d4cb38d8747e4b287def470a0c60a";
export const GHOSTTY_WEB_WASM_INTEGRITY =
  "sha256-1vAybxh0rSzp8onjpKDF81B9TLONh0fksofe9HCgxgo=";

let ghosttyPromise = null;

async function sha256HexIfAvailable(buffer) {
  const subtle = globalThis.crypto?.subtle;
  if (!subtle || typeof subtle.digest !== "function") return null;
  const digest = await subtle.digest("SHA-256", buffer);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

export function loadGhosttyWeb(wasmUrl = GHOSTTY_WEB_WASM_URL) {
  if (!ghosttyPromise) {
    ghosttyPromise = (async () => {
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

      const mod = await WebAssembly.compile(bytes);
      const instance = await WebAssembly.instantiate(mod, {
        env: {
          log: () => {},
        },
      });
      return new Ghostty(instance);
    })().catch((err) => {
      ghosttyPromise = null;
      throw err;
    });
  }

  return ghosttyPromise;
}
