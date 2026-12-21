/**
 * Browser-side Ghostty GHOSTSNP v1 snapshot decoder using the pinned official
 * `libghostty-vt` WebAssembly module (`/wasm/ghostty-vt-small.wasm`).
 *
 * Decodes a binary `GHOSTSNP` v1 snapshot via `ghostty_snapshot_decoder_new_buf`
 * + `ghostty_snapshot_decoder_decode`, then formats the restored terminal state
 * into VT for the active screen via `ghostty_formatter_terminal_new`
 * (`GHOSTTY_FORMATTER_FORMAT_VT`, `TRIM = false`, `EXTRAS = ALL`).
 */

const GHOSTTY_FORMATTER_OPT_EMIT = 1;
const GHOSTTY_FORMATTER_OPT_TRIM = 3;
const GHOSTTY_FORMATTER_OPT_EXTRAS = 5;
const GHOSTTY_FORMATTER_FORMAT_VT = 1;
const GHOSTTY_FORMATTER_EXTRAS_ALL = 0xfff;
const GHOSTTY_OUT_OF_SPACE = -3;
const MAX_HYDRATION_BYTES = 32 * 1024 * 1024;

const GHOSTTY_TERMINAL_DATA_COLS = 1;
const GHOSTTY_TERMINAL_DATA_ROWS = 2;
const GHOSTTY_TERMINAL_DATA_CURSOR_X = 3;
const GHOSTTY_TERMINAL_DATA_CURSOR_Y = 4;
const GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN = 6;
const GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE = 7;

let wasmExportsPromise = null;

export const GHOSTTY_WASM_INTEGRITY = "sha256-BYuKvGSNQ+Abzbxul9Jr8RtbMuowQA1yUn7t5t7ZVzI=";

export async function loadGhosttyWasm(wasmUrl = "/wasm/ghostty-vt-small.wasm") {
  if (!wasmExportsPromise) {
    wasmExportsPromise = (async () => {
      const resp = await fetch(wasmUrl, {
        credentials: "same-origin",
        integrity: GHOSTTY_WASM_INTEGRITY,
      }).catch(() => {
        throw new Error("Ghostty WASM fetch or integrity check failed");
      });
      if (!resp.ok) {
        throw new Error(`Failed to fetch Ghostty WASM (${resp.status})`);
      }
      const bytes = await resp.arrayBuffer();
      const { instance } = await WebAssembly.instantiate(bytes, {});
      return instance.exports;
    })().catch((error) => {
      wasmExportsPromise = null;
      throw error;
    });
  }
  return wasmExportsPromise;
}

/**
 * Decodes a complete `GHOSTSNP` v1 binary snapshot into VT hydration bytes
 * plus verified terminal dimensions and screen metadata.
 *
 * @param {Uint8Array} snapshotBytes
 * @param {object} [wasmExports] optional preloaded WASM exports (for unit tests)
 */
export async function decodeGhosttySnapshotToVT(snapshotBytes, wasmExports = null) {
  const ex = wasmExports || (await loadGhosttyWasm());
  const mem = () => new Uint8Array(ex.memory.buffer);
  const dv = () => new DataView(ex.memory.buffer);
  const check = (op, rc) => {
    if (rc !== 0) {
      throw new Error(`libghostty-vt ${op} failed with code ${rc}`);
    }
  };

  if (!(snapshotBytes instanceof Uint8Array) || snapshotBytes.byteLength < 10) {
    throw new Error("Invalid GHOSTSNP payload");
  }

  let inPtr = 0;
  let decSlot = 0;
  let termSlot = 0;
  let fmtSlot = 0;
  let optPtr = 0;
  let valPtr = 0;
  let outLenSlot = 0;
  let dec = 0;
  let term = 0;
  let fmt = 0;
  let outPtr = 0;
  let capacity = 0;

  try {
    inPtr = ex.ghostty_wasm_alloc(snapshotBytes.byteLength);
    if (inPtr === 0) throw new Error("WASM OOM allocating snapshot input");
    mem().set(snapshotBytes, inPtr);

    decSlot = ex.ghostty_wasm_alloc_opaque();
    if (decSlot === 0) throw new Error("WASM OOM allocating decoder slot");
    check("snapshot_decoder_new_buf", ex.ghostty_snapshot_decoder_new_buf(0, decSlot, inPtr, snapshotBytes.byteLength));
    dec = ex.ghostty_wasm_take_opaque(decSlot);

    termSlot = ex.ghostty_wasm_alloc_opaque();
    if (termSlot === 0) throw new Error("WASM OOM allocating terminal slot");
    check("snapshot_decoder_decode", ex.ghostty_snapshot_decoder_decode(dec, termSlot));
    term = ex.ghostty_wasm_take_opaque(termSlot);

    valPtr = ex.ghostty_wasm_alloc(8);
    if (valPtr === 0) throw new Error("WASM OOM allocating terminal value buffer");
    const getU16 = (key) => {
      check(`terminal_get(${key})`, ex.ghostty_terminal_get(term, key, valPtr));
      return dv().getUint16(valPtr, true);
    };
    const getU8 = (key) => {
      check(`terminal_get(${key})`, ex.ghostty_terminal_get(term, key, valPtr));
      return dv().getUint8(valPtr);
    };

    const cols = getU16(GHOSTTY_TERMINAL_DATA_COLS);
    const rows = getU16(GHOSTTY_TERMINAL_DATA_ROWS);
    const cursorX = getU16(GHOSTTY_TERMINAL_DATA_CURSOR_X);
    const cursorY = getU16(GHOSTTY_TERMINAL_DATA_CURSOR_Y);
    const activeScreen = getU8(GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN);
    const cursorVisible = getU8(GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE) !== 0;

    fmtSlot = ex.ghostty_wasm_alloc_opaque();
    if (fmtSlot === 0) throw new Error("WASM OOM allocating formatter slot");
    check("formatter_terminal_new", ex.ghostty_formatter_terminal_new(0, fmtSlot, term));
    fmt = ex.ghostty_wasm_take_opaque(fmtSlot);

    optPtr = ex.ghostty_wasm_alloc(8);
    if (optPtr === 0) throw new Error("WASM OOM allocating formatter options");
    dv().setInt32(optPtr, GHOSTTY_FORMATTER_FORMAT_VT, true);
    check("formatter_set(EMIT)", ex.ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_EMIT, optPtr));

    dv().setUint8(optPtr, 0);
    check("formatter_set(TRIM)", ex.ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_TRIM, optPtr));

    dv().setUint32(optPtr, GHOSTTY_FORMATTER_EXTRAS_ALL, true);
    check("formatter_set(EXTRAS)", ex.ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_EXTRAS, optPtr));

    outLenSlot = ex.ghostty_wasm_alloc(4);
    if (!outLenSlot) throw new Error("WASM OOM allocating formatter length");
    const measured = ex.ghostty_formatter_format_buf(fmt, 0, 0, outLenSlot);
    if (measured !== GHOSTTY_OUT_OF_SPACE) check("formatter_format_buf(length)", measured);
    capacity = dv().getUint32(outLenSlot, true);
    if (capacity > MAX_HYDRATION_BYTES) throw new Error("Formatted snapshot exceeded 32 MiB limit");

    let vtBytes = new Uint8Array();
    if (capacity > 0) {
      outPtr = ex.ghostty_wasm_alloc(capacity);
      if (!outPtr) throw new Error("WASM OOM allocating formatter output");
      check("formatter_format_buf", ex.ghostty_formatter_format_buf(fmt, outPtr, capacity, outLenSlot));
      vtBytes = mem().slice(outPtr, outPtr + dv().getUint32(outLenSlot, true));
    }

    return {
      vtBytes,
      cols,
      rows,
      cursorX,
      cursorY,
      activeScreen,
      cursorVisible,
    };
  } finally {
    if (outPtr !== 0) ex.ghostty_wasm_free(outPtr, capacity);
    if (fmt !== 0) ex.ghostty_formatter_free(fmt);
    if (term !== 0) ex.ghostty_terminal_free(term);
    if (dec !== 0) ex.ghostty_snapshot_decoder_free(dec);
    if (outLenSlot !== 0) ex.ghostty_wasm_free(outLenSlot, 4);
    if (optPtr !== 0) ex.ghostty_wasm_free(optPtr, 8);
    if (valPtr !== 0) ex.ghostty_wasm_free(valPtr, 8);
    if (fmtSlot !== 0) ex.ghostty_wasm_free_opaque(fmtSlot);
    if (termSlot !== 0) ex.ghostty_wasm_free_opaque(termSlot);
    if (decSlot !== 0) ex.ghostty_wasm_free_opaque(decSlot);
    if (inPtr !== 0) ex.ghostty_wasm_free(inPtr, snapshotBytes.byteLength);
  }
}
