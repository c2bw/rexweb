/**
 * Multi-pane Phoenix LiveView hook for interactive Rex terminals.
 *
 * Each terminal pane mounts its own isolated `phx-update="ignore"` DOM container
 * with stable `data-session-id` and `data-block-id` attributes:
 * - Requests a scoped single-use grant via LiveView `request_terminal_grant`
 *   on mount (and on explicit `terminal:resnapshot` events targeting this block).
 * - Connects to `/ws/terminal` (`rexweb.terminal.v1`), authenticates in the
 *   first JSON frame, stages `0x01` `GHOSTSNP` v1 chunks, hydrates via
 *   `/wasm/ghostty-vt-small.wasm` with `onData` suppressed, and streams live
 *   `0x02` VT frames with end-to-end backpressure via `term.write(bytes, cb)`.
 * - Supports clipboard paste via `{"type":"paste","text":...}` (`Terminals.paste/3`)
 *   without double-wrapping bracketed paste.
 */

import { rendererCompletion, scheduleFrame } from "./frame.js";
import { Terminal, FitAddon, KeyEncoderOption } from "ghostty-web";
import { loadGhosttyWeb } from "./ghostty_web_loader.js";
import { BufferSearch } from "./buffer_search.js";
import { decodeGhosttySnapshotToVT } from "./ghostty_snapshot.js";
import {
  FRAME_OUTPUT,
  FRAME_SNAPSHOT,
  MAX_SNAPSHOT_BYTES,
  MAX_OUTPUT_BYTES,
  concatUint8Arrays,
  decodeBinaryFrame,
  parseControlMessage,
  parseSequence,
} from "./protocol.js";

const RESIZE_DEBOUNCE_MS = 150;
const FIT_RETRY_MS = 750;
const MAX_FIT_RETRIES = 2;
const MAX_WS_BUFFERED_BYTES = 6 * 256 * 1024 + 128;
const MAX_PENDING_INPUTS = 64;
const MAX_QUEUED_EVENTS = 4096;
const MAX_RETRIES = 6;
const ATTACH_TIMEOUT_MS = 15_000;

const HEARTBEAT_INTERVAL_MS = 20_000;
const HEARTBEAT_TIMEOUT_MS = 10_000;
const CLIPBOARD_NOTICE_MS = 2_000;
const DOM_DELTA_PIXEL = 0;
const DOM_DELTA_LINE = 1;
const DOM_DELTA_PAGE = 2;
const WHEEL_IDLE_RESET_MS = 200;
const MAX_WHEEL_STEPS = 5;
const encoder = new TextEncoder();
const BLOCKED_CLOSE_CODES = new Set([4001, 4002, 4004, 4005, 1008]);
const BLOCKED_ERRORS = new Set(["protocol_error", "snapshot_too_large", "target_unavailable"]);
const HEX_COLOR = /^#[0-9a-f]{6}$/i;

const ANSI_COLOR_KEYS = [
  "black",
  "red",
  "green",
  "yellow",
  "blue",
  "magenta",
  "cyan",
  "white",
  "brightBlack",
  "brightRed",
  "brightGreen",
  "brightYellow",
  "brightBlue",
  "brightMagenta",
  "brightCyan",
  "brightWhite",
];

// Ghostty default 16-color palette (Tomorrow Night) as fallback lookup for diagnostics
const GHOSTTY_DEFAULT_PALETTE = [
  0x1d1f21, 0xcc6666, 0xb5bd68, 0xf0c674, 0x81a2be, 0xb294bb, 0x8abeb7, 0xc5c8c6,
  0x666666, 0xd54e53, 0xb9ca4a, 0xe7c547, 0x7aa6da, 0xc397d8, 0x70c0b1, 0xeaeaea,
];

function parseHexColor(hex) {
  if (typeof hex !== "string" || !HEX_COLOR.test(hex)) return null;
  return parseInt(hex.slice(1), 16);
}

const TERMINAL_THEMES = {
  dark: {
    background: "#15191f",
    foreground: "#e6e8ec",
    cursor: "#e6e8ec",
    selectionBackground: "#343a46",
  },
  light: {
    background: "#ffffff",
    foreground: "#1f1d24",
    cursor: "#1f1d24",
    selectionBackground: "#d9d5e0",
  },
  "high-contrast": {
    background: "#000000",
    foreground: "#ffffff",
    cursor: "#facc15",
    selectionBackground: "#1d4ed8",
  },
  nordic: {
    background: "#191e29",
    foreground: "#eceff4",
    cursor: "#88c0d0",
    selectionBackground: "#344156",
  },
};

const THEME_COLORS = Object.keys(TERMINAL_THEMES.dark);

async function writeClipboard(text) {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch {
    // The clipboard API can be unavailable on private HTTP origins.
  }

  let written = false;
  const writePlainText = (event) => {
    if (!event.clipboardData) return;
    event.clipboardData.setData("text/plain", text);
    event.preventDefault();
    event.stopPropagation();
    written = true;
  };
  document.addEventListener("copy", writePlainText, true);
  try {
    return document.execCommand("copy") && written;
  } catch {
    return false;
  } finally {
    document.removeEventListener("copy", writePlainText, true);
  }
}

function selectedTerminalText(wasm, start, end) {
  if (!start || !end) return "";
  if (start.absoluteRow > end.absoluteRow ||
      (start.absoluteRow === end.absoluteRow && start.col > end.col)) {
    [start, end] = [end, start];
  }

  const historyLength = wasm.getScrollbackLength();
  const rows = [];
  for (let row = start.absoluteRow; row <= end.absoluteRow; row++) {
    const inHistory = row < historyLength;
    const index = inHistory ? row : row - historyLength;
    const cells = inHistory ? wasm.getScrollbackLine(index) : wasm.getLine(index);
    if (!cells) continue;

    let first = row === start.absoluteRow ? start.col : 0;
    const last = row === end.absoluteRow ? end.col : cells.length - 1;
    if (cells[first]?.width === 0 && cells[first - 1]?.width === 2) first--;

    let text = "";
    for (let column = first; column <= last; column++) {
      const cell = cells[column];
      if (!cell || cell.width === 0) continue;
      const grapheme = cell.grapheme_len > 0 && (inHistory
        ? wasm.getScrollbackGraphemeString(index, column)
        : wasm.getGraphemeString(index, column));
      text += grapheme || String.fromCodePoint(cell.codepoint || 32);
    }
    rows.push(text.trimEnd());
  }
  return rows.join("\n");
}

class RexWebTerminal extends Terminal {
  // ghostty-web focuses every terminal that it opens, so the last pane of a layout would
  // take the keyboard. The hook gives it to the focused pane instead.
  focus() {
    if (!this.opening) super.focus();
  }

  open(element) {
    this.opening = true;
    try {
      super.open(element);
    } finally {
      this.opening = false;
    }
    this.inputHandler?.encoder?.setOption?.(
      KeyEncoderOption.ALT_ESC_PREFIX,
      this.wasmTerm?.getMode?.(1036, false) ?? true
    );
    const selection = this.selectionManager;
    const finishSelection = selection.boundMouseUpHandler;
    document.removeEventListener("mouseup", finishSelection);
    selection.boundMouseUpHandler = (event) => {
      // ghostty-web reads the cell under a plain click as selected text.
      // Clear a collapsed mouse range before its automatic clipboard write.
      if (selection.isSelecting && !selection.hasSelection()) {
        selection.selectionStart = null;
        selection.selectionEnd = null;
      }
      finishSelection(event);
    };
    document.addEventListener("mouseup", selection.boundMouseUpHandler);
    // Wide glyphs occupy two cells but should appear only once in copied text.
    selection.getSelection = () =>
      selectedTerminalText(this.wasmTerm, selection.selectionStart, selection.selectionEnd);
    // ghostty-web 0.4.0 select()/selectAll() use getViewportY() + row instead of
    // viewportRowToAbsolute(row), breaking search highlights & Copy Mode when scrollback > 0.
    selection.select = (col, row, len) => {
      const dims = this.wasmTerm.getDimensions();
      const clampedRow = Math.max(0, Math.min(row, dims.rows - 1));
      const clampedCol = Math.max(0, Math.min(col, dims.cols - 1));
      let endRow = clampedRow;
      let endCol = clampedCol + Math.max(1, len) - 1;
      while (endCol >= dims.cols) {
        endCol -= dims.cols;
        endRow++;
      }
      endRow = Math.min(endRow, dims.rows - 1);
      selection.selectionStart = {
        col: clampedCol,
        absoluteRow: selection.viewportRowToAbsolute(clampedRow),
      };
      selection.selectionEnd = {
        col: endCol,
        absoluteRow: selection.viewportRowToAbsolute(endRow),
      };
      selection.requestRender();
      selection.selectionChangedEmitter?.fire();
    };
    selection.selectAll = () => {
      const dims = this.wasmTerm.getDimensions();
      selection.selectionStart = { col: 0, absoluteRow: selection.viewportRowToAbsolute(0) };
      selection.selectionEnd = {
        col: Math.max(0, dims.cols - 1),
        absoluteRow: selection.viewportRowToAbsolute(Math.max(0, dims.rows - 1)),
      };
      selection.requestRender();
      selection.selectionChangedEmitter?.fire();
    };
  }

  handleFontChange() {
    this.clearSelection();
    if (!this.renderer || !this.wasmTerm) return;
    this.renderer.devicePixelRatio = window.devicePixelRatio || 1;
    this.renderer.resize(this.cols, this.rows);
    this.renderer.render(this.wasmTerm, true, this.viewportY, this);
  }

  handleOptionChange(key, value, previous) {
    if (key === "theme") {
      // ghostty-web 0.4.0 only configures the WASM colors when creating a
      // terminal. Update the canvas colors as well before resetting for hydration.
      this.renderer?.setTheme(value);
    } else {
      super.handleOptionChange(key, value, previous);
    }
  }

  parseColorToHex(color) {
    // The pinned WASM uses zero for an unspecified color and reads RGB
    // from the low 24 bits. Keep explicit black distinct from an unset color.
    return color === "#000000" ? 0x1000000 : super.parseColorToHex(color);
  }

  reset() {
    this.clearSelection();
    super.reset();
    // ghostty-web 0.4.0 leaves the selection manager on the old WASM terminal.
    this.selectionManager.wasmTerm = this.wasmTerm;
  }

  resize(cols, rows) {
    this.assertOpen();
    if (cols === this.cols && rows === this.rows) return;
    this.cols = cols;
    this.rows = rows;
    this.wasmTerm.resize(cols, rows);
    // ghostty-web 0.4.0's Terminal.resize overwrites canvas.width/height without
    // devicePixelRatio after renderer.resize(), wiping ctx.scale() and context state.
    if (this.renderer) {
      this.renderer.devicePixelRatio = window.devicePixelRatio || 1;
      this.renderer.resize(cols, rows);
    }
    this.resizeEmitter.fire({ cols, rows });
    this.renderer?.render(this.wasmTerm, true, this.viewportY, this);
  }

  startRenderLoop() {
    let syncHoldSince = 0;
    let wasSyncing = false;
    const renderFrame = () => {
      if (this.isDisposed || !this.isOpen) return;
      const syncing = Boolean(this.wasmTerm?.getMode?.(2026, false));
      const now = performance.now();
      if (syncing) {
        if (!syncHoldSince) syncHoldSince = now;
        wasSyncing = true;
        // Defer painting while DEC mode 2026 (Synchronized Output) is active,
        // with a 150ms safety deadline so an unclosed sequence never stalls rendering.
        if (now - syncHoldSince < 150) {
          this.animationFrameId = requestAnimationFrame(renderFrame);
          return;
        }
      }
      const forceFull = wasSyncing && !syncing;
      syncHoldSince = 0;
      wasSyncing = false;
      this.renderer.render(this.wasmTerm, forceFull, this.viewportY, this, this.scrollbarOpacity);
      const cursor = this.wasmTerm.getCursor();
      if (cursor.y !== this.lastCursorY) {
        this.lastCursorY = cursor.y;
        this.cursorMoveEmitter.fire();
      }
      this.animationFrameId = requestAnimationFrame(renderFrame);
    };
    renderFrame();
  }
}

function readPrefs() {
  try {
    const rawTheme = localStorage.getItem("rexweb:theme") || "dark";
    let themeObj = Object.hasOwn(TERMINAL_THEMES, rawTheme) ? TERMINAL_THEMES[rawTheme] : TERMINAL_THEMES.dark;
    if (rawTheme === "custom") {
      const custom = JSON.parse(localStorage.getItem("rexweb:custom_theme") || "null");
      if (parseHexColor(custom?.background) !== null && parseHexColor(custom?.foreground) !== null) {
        themeObj = { ...TERMINAL_THEMES.dark };
        for (const key of THEME_COLORS) {
          if (parseHexColor(custom[key]) !== null) themeObj[key] = custom[key];
        }
      }
    }
    const rawSize = parseInt(localStorage.getItem("rexweb:font_size") || "14", 10);
    const fontSize = Number.isFinite(rawSize) ? Math.max(11, Math.min(22, rawSize)) : 14;
    const fontFamily = localStorage.getItem("rexweb:font_family") || "monospace";
    const cursorStyle = localStorage.getItem("rexweb:cursor_style") || "block";
    const cursorBlink = localStorage.getItem("rexweb:cursor_blink") !== "false";
    return { themeObj, fontSize, fontFamily, cursorStyle, cursorBlink };
  } catch {
    return {
      themeObj: TERMINAL_THEMES.dark,
      fontSize: 14,
      fontFamily: "monospace",
      cursorStyle: "block",
      cursorBlink: true,
    };
  }
}

export const TerminalHook = {
  mounted() {
    this.hostId = this.el.dataset.hostId || "local";
    this.sessionId = this.el.dataset.sessionId;
    this.blockId = this.el.dataset.blockId;
    this.term = null;
    this.fitAddon = null;
    this.searchAddon = null;
    this.phase = "connecting";
    this.attempt = null;
    this.retryCount = 0;
    this.retryTimer = null;
    this.retryExhausted = false;
    this.liveViewOnline = true;
    this.resizeTimer = null;
    this.resizeObserver = null;
    this.statusText = "Connecting…";
    this.inputNotice = "";
    this.inputNoticeKind = null;
    this.copyMode = false;
    this.altNumpadDigits = "";
    this.altNumpadTimer = null;
    this.resetWheelState();

    this.pendingRestart = null;

    this.readyPromise = this.initTerminal()
      .then(() => {
        if (this.phase !== "disposed") {
          const opts = this.pendingRestart || {};
          this.pendingRestart = null;
          this.restart(opts);
        }
      })
      .catch((err) => {
        if (this.phase === "disposed") return;
        this.endAttachment("blocked", `Renderer failed: ${err?.message || "wasm error"}`);
      });

    this.handleEvent("terminal:resnapshot", (payload) => {
      if (!payload.block_id || payload.block_id === this.blockId) {
        this.restart();
      }
    });

    this.handleEvent("terminal:focus", (payload) => {
      if (payload.block_id === this.blockId && this.term && !this.hasActiveOverlay()) {
        this.activateTerminal();
        this.term.focus();
      }
    });

    this.handleEvent("terminal:takeover", (payload) => {
      if (payload.block_id === this.blockId) {
        this.restart({ takeover: true });
      }
    });

    this.handleEvent("terminal:search", (payload) => {
      if (payload.block_id !== this.blockId || !this.searchAddon) return;
      if (payload.action === "clear") {
        this.searchAddon.clearDecorations();
      } else if (payload.action === "prev") {
        this.searchAddon.findPrevious(payload.query || "");
      } else {
        this.searchAddon.findNext(payload.query || "");
      }
    });

    this.handleEvent("terminal:copy_mode", (payload) => {
      if (payload.block_id !== this.blockId || !this.term) return;
      this.setCopyMode(!this.copyMode);
    });

    this.onCopyKeyDown = (e) => {
      if (!this.copyMode || !this.term || e.defaultPrevented || !this.el.contains(e.target)) return;
      if (e.isComposing || e.keyCode === 229) return;
      const copyShortcut = this.handleCopyShortcut(e);
      e.preventDefault();
      e.stopPropagation();
      if (copyShortcut) return;

      if (e.key === "Escape" || e.key === "q") {
        this.setCopyMode(false);
      } else if (e.key === "k" || e.key === "ArrowUp") {
        this.term.scrollLines(-1);
      } else if (e.key === "j" || e.key === "ArrowDown") {
        this.term.scrollLines(1);
      } else if (e.key === "PageUp") {
        this.term.scrollPages(-1);
      } else if (e.key === "PageDown") {
        this.term.scrollPages(1);
      } else if (e.key === "g") {
        this.term.scrollToTop();
      } else if (e.key === "G") {
        this.term.scrollToBottom();
      } else if (e.key === "a") {
        this.term.selectAll();
      } else if (e.key === "y") {
        this.copySelectionAndExit();
      }
    };
    window.addEventListener("keydown", this.onCopyKeyDown, true);

    this.onPrefsChanged = () => this.applyPrefs();
    window.addEventListener("rexweb:prefs-changed", this.onPrefsChanged);

    this.onVisibilityChange = () => this.handleVisibilityChange();
    document.addEventListener("visibilitychange", this.onVisibilityChange);
  },

  handleVisibilityChange() {
    if (typeof document === "undefined" || document.hidden || !this.liveViewOnline) return;
    if (this.phase === "closed" && this.retryExhausted) {
      this.restart({ focusOnConnect: false });
    } else if (this.phase === "recovering" && this.retryTimer) {
      this.cancelRetry();
      this.requestGrant(false, false);
    }
  },

  handleTerminalKey(event) {
    if (this.handleCopyShortcut(event)) return true;

    const wasm = this.term?.wasmTerm;
    const altEscPrefix = wasm?.getMode ? wasm.getMode(1036, false) : true;
    const encoder = this.term?.inputHandler?.encoder;
    if (encoder) {
      encoder.setOption(KeyEncoderOption.ALT_ESC_PREFIX, altEscPrefix);
      if (wasm?.getMode) {
        encoder.setOption(KeyEncoderOption.KEYPAD_KEY_APPLICATION, wasm.getMode(66, false));
      }
    }

    // ghostty-web 0.4.0 hardcodes Tab to "\t" even when Shift is held, bypassing
    // its KeyEncoder (which encodes Shift+Tab as CSI Z / "\x1b[Z").
    if (
      event.shiftKey &&
      !event.ctrlKey &&
      !event.altKey &&
      !event.metaKey &&
      (event.code === "Tab" || event.key === "Tab")
    ) {
      this.clearAltNumpad();
      event.stopPropagation();
      this.sendInputFn?.("\x1b[Z");
      return true;
    }

    // Alt/AltGr + Numpad decimal codes (e.g. Alt+126 / AltGr+126 -> "~"):
    // ghostty-web 0.4.0 intercepts Numpad keydowns and sends ESC+digit or raw
    // digits immediately, and swallows OS-synthesized beforeinput on this.el.
    const isAltNumpadModifier =
      (event.altKey || Boolean(event.getModifierState?.("AltGraph"))) &&
      !event.metaKey &&
      !event.shiftKey;
    if (
      isAltNumpadModifier &&
      typeof event.code === "string" &&
      /^Numpad[0-9]$/.test(event.code)
    ) {
      if (!event.repeat) {
        clearTimeout(this.altNumpadTimer);
        this.altNumpadTimer = null;
        this.altNumpadDigits = `${this.altNumpadDigits || ""}${event.code.slice(6)}`.slice(0, 7);
      }
      event.stopPropagation();
      return true;
    }

    if (
      this.altNumpadDigits &&
      !["Alt", "AltGraph", "Control", "Shift"].includes(event.key)
    ) {
      this.clearAltNumpad();
    }

    // ghostty-web 0.4.0 drops Alt+<key> when macOS Option produces a non-ASCII
    // character (e.g. Option+M -> "µ") and lowercases Alt+Shift+[A-Z].
    if (
      altEscPrefix &&
      event.altKey &&
      !event.ctrlKey &&
      !event.metaKey &&
      !event.getModifierState?.("AltGraph") &&
      typeof event.key === "string"
    ) {
      let altChar = null;
      if (event.key.length === 1 && event.key.charCodeAt(0) >= 128 && typeof event.code === "string") {
        if (/^Key[A-Z]$/.test(event.code)) {
          const letter = event.code.slice(3);
          altChar = event.shiftKey ? letter : letter.toLowerCase();
        } else if (/^Digit[0-9]$/.test(event.code) && !event.shiftKey) {
          altChar = event.code.slice(5);
        }
      } else if (event.shiftKey && event.key.length === 1 && event.key >= "A" && event.key <= "Z") {
        altChar = event.key;
      }

      if (altChar !== null) {
        event.stopPropagation();
        this.sendInputFn?.(`\x1b${altChar}`);
        return true;
      }
    }

    return false;
  },

  clearAltNumpad() {
    clearTimeout(this.altNumpadTimer);
    this.altNumpadTimer = null;
    this.altNumpadDigits = "";
  },

  handleTerminalKeyUp(event) {
    if (!this.altNumpadDigits) return;
    if (
      event.key !== "Alt" &&
      event.key !== "AltGraph" &&
      event.code !== "AltLeft" &&
      event.code !== "AltRight"
    ) {
      return;
    }
    const digits = this.altNumpadDigits;
    this.altNumpadDigits = "";
    clearTimeout(this.altNumpadTimer);
    // Defer one macrotask so OS-synthesized beforeinput (e.g. Windows WM_CHAR)
    // takes precedence when present without duplicating the character.
    this.altNumpadTimer = setTimeout(() => {
      this.altNumpadTimer = null;
      const codePoint = parseInt(digits, 10);
      if (
        Number.isInteger(codePoint) &&
        codePoint > 0 &&
        codePoint <= 0x10ffff &&
        (codePoint < 0xd800 || codePoint > 0xdfff)
      ) {
        this.sendInputFn?.(String.fromCodePoint(codePoint));
      }
    }, 0);
  },

  mouseCoords(event) {
    const canvas = this.el?.querySelector?.("canvas");
    if (!canvas || !this.term) return null;
    const rect = canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return null;
    const clientX = Number.isFinite(event.clientX) ? event.clientX : rect.left;
    const clientY = Number.isFinite(event.clientY) ? event.clientY : rect.top;
    const col = Math.max(
      1,
      Math.min(this.term.cols, Math.floor(((clientX - rect.left) / rect.width) * this.term.cols) + 1)
    );
    const row = Math.max(
      1,
      Math.min(this.term.rows, Math.floor(((clientY - rect.top) / rect.height) * this.term.rows) + 1)
    );
    return { col, row };
  },

  getMouseMode(mode) {
    const wasm = this.term?.wasmTerm;
    return typeof wasm?.getMode === "function" ? Boolean(wasm.getMode(mode, false)) : false;
  },

  sendMouseEvent(event, suffix, baseCode = null, repeat = 1) {
    if (
      this.phase !== "live" ||
      this.copyMode ||
      !this.term?.hasMouseTracking?.() ||
      !this.attempt?.writable ||
      this.attempt.ws?.readyState !== WebSocket.OPEN ||
      repeat < 1
    ) {
      return false;
    }
    const coords = this.mouseCoords(event);
    if (!coords) return false;
    const btn = baseCode !== null ? baseCode : event.button === 1 ? 1 : event.button === 2 ? 2 : 0;
    const mods = (event.shiftKey ? 4 : 0) + (event.altKey ? 8 : 0) + (event.ctrlKey ? 16 : 0);
    const cb = btn + mods;
    const hasSgr =
      typeof this.term?.wasmTerm?.getMode === "function" ? this.getMouseMode(1006) : true;
    let seq = null;
    if (hasSgr) {
      seq = `\x1b[<${cb};${coords.col};${coords.row}${suffix}`;
    } else {
      // X10/VT200 fallback: only emit release/press representable in printable UTF-8/ASCII (<= 95)
      const x10Btn = suffix === "m" ? 3 + mods : cb;
      if (x10Btn + 32 <= 127 && coords.col + 32 <= 127 && coords.row + 32 <= 127) {
        seq = "\x1b[M" + String.fromCharCode(x10Btn + 32, coords.col + 32, coords.row + 32);
      }
    }
    if (!seq) return false;
    this.submitInput("input", "data", repeat === 1 ? seq : seq.repeat(repeat), 64 * 1024);
    return true;
  },

  resetWheelState() {
    this.wheelState = { x: 0, y: 0, lastAt: 0 };
  },

  consumeWheelSteps(axis, delta, deltaMode, stepPx, cellHeight, rows, now = performance.now()) {
    if (!Number.isFinite(delta) || delta === 0) return 0;
    let deltaPx;
    if (deltaMode === DOM_DELTA_LINE) {
      const scaled = Math.abs(delta) * cellHeight;
      deltaPx = Math.sign(delta) * (Math.abs(delta) >= 1 ? Math.max(stepPx, scaled) : scaled);
    } else if (deltaMode === DOM_DELTA_PAGE) {
      deltaPx = delta * rows * cellHeight;
    } else {
      deltaPx = delta;
    }
    if (!this.wheelState) this.resetWheelState();
    const state = this.wheelState;
    if (now - state.lastAt > WHEEL_IDLE_RESET_MS) {
      state.x = 0;
      state.y = 0;
    }
    if (state[axis] !== 0 && Math.sign(state[axis]) !== Math.sign(deltaPx)) {
      state[axis] = 0;
    }
    state.lastAt = now;
    state[axis] += deltaPx;
    const rawSteps = Math.trunc(state[axis] / stepPx);
    if (rawSteps === 0) return 0;
    state[axis] -= rawSteps * stepPx;
    return Math.sign(rawSteps) * Math.min(MAX_WHEEL_STEPS, Math.abs(rawSteps));
  },

  handleTerminalWheel(event) {
    const term = this.term;
    if (!term) return false;

    const wasm = term.wasmTerm;
    const isAlternate = Boolean(wasm?.isAlternateScreen?.());

    // Copy Mode pauses PTY input; on the primary screen let ghostty-web scroll local history.
    if (this.copyMode) {
      return isAlternate;
    }

    const cellHeight = term.renderer?.getMetrics?.()?.height || 20;
    const rows = term.rows || 24;
    const deltaX = Number.isFinite(event.deltaX) ? event.deltaX : 0;
    const deltaY = Number.isFinite(event.deltaY) ? event.deltaY : 0;
    const deltaMode = event.deltaMode ?? DOM_DELTA_PIXEL;
    const now = typeof event.timeStamp === "number" && event.timeStamp > 0 ? event.timeStamp : performance.now();

    // ghostty-web 0.4.0's capture-phase wheel handler ignores mouse tracking and
    // unconditionally emits Up/Down arrows on the alternate screen. Intercept via
    // attachCustomWheelEventHandler so TUIs with mouse reporting (?1000h/?1002h/?1003h)
    // receive SGR/X10 wheel events (64/65/66/67) instead of arrow keys.
    if (term.hasMouseTracking?.()) {
      if (event.shiftKey && !isAlternate) return false;
      if (
        this.phase !== "live" ||
        !this.attempt?.writable ||
        this.attempt.ws?.readyState !== WebSocket.OPEN
      ) {
        return isAlternate;
      }
      const stepPx = Math.max(32, Math.round(cellHeight * 2));
      if (Math.abs(deltaY) >= Math.abs(deltaX)) {
        const steps = this.consumeWheelSteps("y", deltaY, deltaMode, stepPx, cellHeight, rows, now);
        if (steps !== 0) {
          this.sendMouseEvent(event, "M", steps < 0 ? 64 : 65, Math.abs(steps));
        }
      } else {
        const steps = this.consumeWheelSteps("x", deltaX, deltaMode, stepPx, cellHeight, rows, now);
        if (steps !== 0) {
          this.sendMouseEvent(event, "M", steps < 0 ? 66 : 67, Math.abs(steps));
        }
      }
      return true;
    }

    // Alternate screen without mouse tracking: honor DEC mode 1007 (Alternate Scroll)
    // and DECCKM (?1h) rather than always synthesizing CSI A / CSI B.
    if (isAlternate) {
      const altScrollEnabled =
        typeof wasm?.getMode === "function" ? Boolean(wasm.getMode(1007, false)) : true;
      if (
        !altScrollEnabled ||
        this.phase !== "live" ||
        !this.attempt?.writable ||
        this.attempt.ws?.readyState !== WebSocket.OPEN
      ) {
        return true;
      }
      const stepPx = Math.max(16, Math.round(cellHeight * 1.5));
      const steps = this.consumeWheelSteps("y", deltaY, deltaMode, stepPx, cellHeight, rows, now);
      if (steps !== 0) {
        const appCursor = typeof wasm?.getMode === "function" && Boolean(wasm.getMode(1, false));
        const seq = steps < 0 ? (appCursor ? "\x1bOA" : "\x1b[A") : appCursor ? "\x1bOB" : "\x1b[B";
        this.submitInput("input", "data", seq.repeat(Math.abs(steps)), 64 * 1024);
      }
      return true;
    }

    return false;
  },

  handleCopyShortcut(event) {
    if (event.altKey || !(event.ctrlKey || event.metaKey) || event.key.toLowerCase() !== "c") return false;
    const text = this.term.getSelection();
    if (!text) return false;
    if (!event.repeat) this.copySelectionAndExit(text);
    return true;
  },

  copySelectionAndExit(text = this.term.getSelection()) {
    if (!text) {
      this.setInputNotice("Select terminal text to copy.", "copy");
      return;
    }
    this.copyText(text);
    if (this.copyMode) this.setCopyMode(false);
  },

  async copyText(text) {
    const copied = await writeClipboard(text);
    if (this.phase === "disposed") return;
    const notice = this.el.parentElement?.querySelector("[data-pane-clipboard-status]");
    if (!notice) return;

    clearTimeout(this.clipboardNoticeTimer);
    notice.textContent = copied ? "Text copied" : "Clipboard write unavailable";
    this.clipboardNoticeTimer = setTimeout(() => {
      notice.textContent = "";
    }, CLIPBOARD_NOTICE_MS);
  },

  setCopyMode(enabled) {
    this.copyMode = Boolean(enabled);
    if (this.copyMode) {
      this.el.dataset.copyMode = "true";
      this.setInputNotice("Web Copy Mode (j/k scroll, a select all, y copy, Esc exit)", "copy");
      if (this.term) this.term.focus();
    } else {
      delete this.el.dataset.copyMode;
      if (this.inputNoticeKind === "copy") this.setInputNotice("");
      if (this.term) {
        this.term.clearSelection();
        this.term.scrollToBottom();
        this.term.focus();
      }
    }
  },

  destroyed() {
    if (this.onCopyKeyDown) {
      window.removeEventListener("keydown", this.onCopyKeyDown, true);
    }
    if (this.onPrefsChanged) {
      window.removeEventListener("rexweb:prefs-changed", this.onPrefsChanged);
    }
    if (this.onVisibilityChange) {
      document.removeEventListener("visibilitychange", this.onVisibilityChange);
    }
    if (this.onWindowMouseUp) {
      window.removeEventListener("mouseup", this.onWindowMouseUp);
    }
    this.phase = "disposed";
    this.clearAltNumpad();
    clearTimeout(this.clipboardNoticeTimer);
    this.cancelRetry();
    this.closeAttempt();
    if (this.resizeObserver) this.resizeObserver.disconnect();
    if (this.term) {
      this.term.dispose();
      this.term = null;
    }
    delete window.__rexwebTerminals?.[this.blockId];
    if (window.__rexwebTerminal === this.diagnostics) delete window.__rexwebTerminal;
    if (window.__rexwebSendActiveInput === this.sendInputFn) delete window.__rexwebSendActiveInput;
  },

  disconnected() {
    this.liveViewOnline = false;
    this.cancelRetry();
    if (["blocked", "closed", "disposed"].includes(this.phase)) return;
    this.closeAttempt();
    this.phase = "recovering";
    this.setStatus("Workspace connection interrupted");
  },

  reconnected() {
    this.liveViewOnline = true;
    if (this.phase === "recovering" && !this.attempt) this.scheduleRetry("Workspace reconnected");
  },

  async initTerminal() {
    const ghostty = await loadGhosttyWeb();
    if (this.phase === "disposed") return;

    const prefs = readPrefs();
    const term = new RexWebTerminal({
      ghostty,
      cursorBlink: prefs.cursorBlink,
      cursorStyle: prefs.cursorStyle,
      fontFamily: prefs.fontFamily,
      fontSize: prefs.fontSize,
      scrollback: Number(this.el.dataset.scrollbackLines ?? 5000),
      theme: prefs.themeObj,
    });

    const fitAddon = new FitAddon();
    const searchAddon = new BufferSearch(term);
    term.loadAddon(fitAddon);
    this.suppressTerminalQueryReplies(term);
    term.open(this.el);
    if (this.el.dataset.focused === "true" && !this.hasActiveOverlay()) term.focus();
    this.el.style.backgroundColor = prefs.themeObj.background;

    this.term = term;
    this.fitAddon = fitAddon;
    this.searchAddon = searchAddon;
    term.selectionManager.copyToClipboard = (text) => this.copyText(text);
    term.attachCustomKeyEventHandler((event) => this.handleTerminalKey(event));
    term.attachCustomWheelEventHandler((event) => this.handleTerminalWheel(event));
    this.el.addEventListener("copy", (event) => {
      const text = term.getSelection();
      if (!text || !event.clipboardData) return;
      event.clipboardData.setData("text/plain", text);
      event.preventDefault();
      event.stopPropagation();
    });
    this.el.addEventListener("contextmenu", (event) => {
      const text = term.getSelection();
      if (!text) return;
      event.preventDefault();
      event.stopImmediatePropagation();
      this.copySelectionAndExit(text);
    }, true);

    let mouseDownBtn = null;
    let lastDragCell = null;

    this.sendInputFn = (data) => {
      if (this.phase !== "disposed" && !this.copyMode) {
        this.submitInput("input", "data", data, 64 * 1024);
      }
    };

    this.activateTerminal = () => {
      window.__rexwebSendActiveInput = this.sendInputFn;
      if (this.diagnostics) window.__rexwebTerminal = this.diagnostics;
    };

    this.el.addEventListener("focusin", () => {
      this.activateTerminal();
    });

    this.el.addEventListener("keyup", (e) => {
      this.handleTerminalKeyUp(e);
    });

    this.el.addEventListener("focusout", () => {
      this.clearAltNumpad();
    });

    // Forward OS-synthesized text insertions (such as Windows Alt+Numpad codes)
    // on the focused contenteditable host before ghostty-web's bubble-phase
    // beforeinput listener drops them with preventDefault().
    this.el.addEventListener(
      "beforeinput",
      (e) => {
        if (e.target !== this.el || this.phase === "disposed" || this.copyMode) return;
        if (
          (e.inputType === "insertText" || e.inputType === "insertReplacementText") &&
          !e.isComposing &&
          typeof e.data === "string" &&
          e.data.length > 0
        ) {
          this.clearAltNumpad();
          e.preventDefault();
          e.stopPropagation();
          this.sendInputFn?.(e.data);
        }
      },
      true
    );

    this.el.addEventListener("mousedown", (e) => {
      if (this.term && (!term.textarea || document.activeElement !== term.textarea)) {
        this.term.focus();
      }
      this.activateTerminal();
      if (this.el.dataset.focused !== "true") {
        this.pushEvent("focus_block", { block_id: this.blockId });
      }
      // Ignore browser Back/Forward side buttons (3/4) and let Shift+click select text in TUIs
      if (e.button > 2 || e.shiftKey) return;
      if (e.button === 2 && term.getSelection()) return;
      mouseDownBtn = e.button === 1 ? 1 : e.button === 2 ? 2 : 0;
      lastDragCell = null;
      this.sendMouseEvent(e, "M", mouseDownBtn);
    });

    this.el.addEventListener("mousemove", (e) => {
      if (this.phase !== "live" || this.copyMode || !this.term?.hasMouseTracking?.()) return;
      if (e.shiftKey) return;
      const anyMotion = this.getMouseMode(1003);
      const dragMotion = anyMotion || this.getMouseMode(1002);
      if (mouseDownBtn !== null && e.buttons !== 0) {
        if (!dragMotion) return;
        const coords = this.mouseCoords(e);
        if (!coords) return;
        const key = `d:${coords.col},${coords.row}`;
        if (key === lastDragCell) return;
        lastDragCell = key;
        this.sendMouseEvent(e, "M", mouseDownBtn + 32);
      } else if (mouseDownBtn === null && anyMotion) {
        const coords = this.mouseCoords(e);
        if (!coords) return;
        const key = `h:${coords.col},${coords.row}`;
        if (key === lastDragCell) return;
        lastDragCell = key;
        this.sendMouseEvent(e, "M", 35);
      }
    });

    this.onWindowMouseUp = (e) => {
      const btn = mouseDownBtn;
      mouseDownBtn = null;
      lastDragCell = null;
      if (btn !== null) this.sendMouseEvent(e, "m", btn);
    };
    window.addEventListener("mouseup", this.onWindowMouseUp);

    // Single-finger touch handling for mobile browsers:
    // - Tap anywhere in the pane to focus the hidden textarea & raise soft keyboard.
    // - If the terminal canvas overflows the mobile container (e.g. desktop-sized TUI like AGY),
    //   let native overflow-auto panning scroll to the bottom/right edges.
    // - Otherwise, cancel browser pull-to-refresh on the very first vertical touchmove so
    //   ghostty-web scrollback and SGR mouse-wheel scrolling work reliably.
    let touchLastY = null;
    let touchStartX = null;
    let touchStartY = null;
    let touchMoved = false;
    let touchNativePan = false;
    let touchAccumY = 0;
    const LINE_HEIGHT_PX = 20;

    const isMobileOverflowing = () =>
      window.innerWidth < 1024 &&
      (this.el.scrollHeight > this.el.clientHeight + 2 ||
        this.el.scrollWidth > this.el.clientWidth + 2);

    this.scrollMobileToBottom = () => {
      if (window.innerWidth < 1024 && this.el.scrollHeight > this.el.clientHeight + 2) {
        this.el.scrollTop = this.el.scrollHeight;
      }
    };

    const focusMobileInput = () => {
      this.activateTerminal();
      if (term.textarea) {
        try {
          term.textarea.focus({ preventScroll: true });
        } catch {
          term.textarea.focus();
        }
      } else if (this.term) {
        this.term.focus();
      }
      if (this.el.dataset.focused !== "true") {
        this.pushEvent("focus_block", { block_id: this.blockId });
      }
    };

    this.el.addEventListener(
      "touchstart",
      (e) => {
        if (e.touches.length === 1) {
          touchStartX = e.touches[0].clientX;
          touchStartY = e.touches[0].clientY;
          touchLastY = touchStartY;
          touchMoved = false;
          touchNativePan = isMobileOverflowing();
          touchAccumY = 0;
        } else {
          touchLastY = null;
          touchMoved = true;
          touchNativePan = false;
        }
      },
      { passive: true }
    );

    this.el.addEventListener(
      "touchmove",
      (e) => {
        if (e.touches.length !== 1 || touchLastY === null || !this.term) return;
        const currentX = e.touches[0].clientX;
        const currentY = e.touches[0].clientY;
        const dx = Math.abs(currentX - (touchStartX ?? currentX));
        const dy = Math.abs(currentY - (touchStartY ?? currentY));
        if (dx > 8 || dy > 8) {
          touchMoved = true;
        }
        // Let native overflow-auto scrolling pan large desktop-sized canvases on mobile
        if (touchNativePan) return;

        // Claim vertical gesture immediately before browser pull-to-refresh / page scroll
        if (dy >= dx && e.cancelable) {
          e.preventDefault();
        }

        const deltaY = touchLastY - currentY;
        touchLastY = currentY;
        touchAccumY += deltaY;

        const lines = Math.trunc(touchAccumY / LINE_HEIGHT_PX);
        if (lines === 0) return;
        touchAccumY -= lines * LINE_HEIGHT_PX;

        if (this.phase === "live" && !this.copyMode && this.term.hasMouseTracking?.()) {
          const touch = e.touches[0];
          const code = lines > 0 ? 65 : 64;
          const steps = Math.min(5, Math.abs(lines));
          this.sendMouseEvent(
            { clientX: touch.clientX, clientY: touch.clientY, shiftKey: false, altKey: false, ctrlKey: false },
            "M",
            code,
            steps
          );
        } else if (typeof this.term.scrollLines === "function") {
          this.term.scrollLines(lines);
        }
      },
      { passive: false }
    );

    this.el.addEventListener(
      "touchend",
      () => {
        const wasTap = !touchMoved;
        touchLastY = null;
        touchStartX = null;
        touchStartY = null;
        touchMoved = false;
        touchNativePan = false;
        touchAccumY = 0;
        if (wasTap) focusMobileInput();
      },
      { passive: true }
    );

    // Bridge mobile soft-keyboard input (Android keyCode 229 / iOS autocorrect & dictation)
    // that ghostty-web's keydown-only handler ignores and container beforeinput blocks.
    if (term.textarea) {
      let suppressNextInput = false;

      const sendSoftKeyboardData = (raw) => {
        if (!raw || this.phase === "disposed" || this.copyMode) return;
        const modified =
          typeof window.__rexwebApplyMobileModifiers === "function"
            ? window.__rexwebApplyMobileModifiers(raw)
            : raw;
        this.submitInput("input", "data", modified, 64 * 1024);
      };

      // ghostty-web 0.4.0 emits composed IME text on compositionend via onData
      // without clearing term.textarea.value. Clear it here so the paired input
      // event does not transmit the composed text a second time.
      term.textarea.addEventListener("compositionend", () => {
        suppressNextInput = true;
        term.textarea.value = "";
        queueMicrotask(() => {
          suppressNextInput = false;
        });
      });

      term.textarea.addEventListener("beforeinput", (e) => {
        if (this.phase === "disposed" || this.copyMode) return;

        if (e.inputType === "insertCompositionText") {
          // Stop bubbling so ghostty-web's container-level beforeinput preventDefault
          // does not cancel mobile IME composition before compositionend fires.
          e.stopPropagation();
          return;
        }

        if (
          (e.inputType === "insertText" || e.inputType === "insertReplacementText") &&
          !e.isComposing &&
          typeof e.data === "string" &&
          e.data.length > 0
        ) {
          this.clearAltNumpad();
          e.preventDefault();
          e.stopPropagation();
          sendSoftKeyboardData(e.data);
          return;
        }

        if (e.inputType === "insertLineBreak" || e.inputType === "insertParagraph") {
          e.preventDefault();
          e.stopPropagation();
          this.submitInput("input", "data", "\r", 64 * 1024);
          return;
        }

        if (e.inputType === "deleteContentBackward") {
          e.preventDefault();
          e.stopPropagation();
          this.submitInput("input", "data", "\x7f", 64 * 1024);
          return;
        }

        if (e.inputType === "deleteWordBackward") {
          e.preventDefault();
          e.stopPropagation();
          this.submitInput("input", "data", "\x17", 64 * 1024);
        }
      });

      term.textarea.addEventListener("input", (e) => {
        if (e.isComposing || suppressNextInput) {
          if (!e.isComposing) term.textarea.value = "";
          return;
        }
        const text = term.textarea.value;
        if (!text) return;
        term.textarea.value = "";
        sendSoftKeyboardData(text);
      });
    }

    const viewportStartRow = () => {
      const buf = term.buffer.active;
      const scrollbackLen = Math.max(0, buf.length - term.rows);
      const offset = typeof term.getViewportY === "function" ? Math.round(term.getViewportY()) : 0;
      return Math.max(0, scrollbackLen - offset);
    };

    const readLineText = (buf, rowIndex) => {
      const line = buf.getLine(rowIndex);
      if (!line) return "";
      const scrollbackLen = buf.type === "alternate" ? 0 : Math.max(0, buf.length - term.rows);
      const wasmTerm = term.wasmTerm;
      let out = "";
      const len = line.length ?? term.cols;
      for (let col = 0; col < len; col++) {
        const cell = line.getCell(col);
        if (!cell) {
          out += " ";
        } else {
          const graphemeLen = cell.cell?.grapheme_len ?? 0;
          if (graphemeLen > 0 && wasmTerm) {
            const gStr =
              rowIndex < scrollbackLen
                ? wasmTerm.getScrollbackGraphemeString?.(rowIndex, col)
                : wasmTerm.getGraphemeString?.(rowIndex - scrollbackLen, col);
            out += gStr || cell.getChars() || " ";
          } else {
            const chars = cell.getChars();
            if (chars) out += chars;
            else if (cell.getWidth() !== 0) out += " ";
          }
        }
      }
      return out.trimEnd();
    };

    // Expose read-only diagnostic handle for Playwright verification
    const handle = {
      getDimensions: () => ({ cols: term.cols, rows: term.rows }),
      getBufferText: () => {
        const buf = term.buffer.active;
        const lines = [];
        for (let i = 0; i < buf.length; i++) {
          lines.push(readLineText(buf, i));
        }
        return lines.join("\n");
      },
      getViewportText: () => {
        const buf = term.buffer.active;
        const lines = [];
        const start = viewportStartRow();
        for (let i = start; i < start + term.rows; i++) {
          lines.push(readLineText(buf, i));
        }
        return lines.join("\n");
      },
      isAlternateBuffer: () => term.buffer.active.type === "alternate",
      getCursor: () => ({ x: term.buffer.active.cursorX, y: term.buffer.active.cursorY }),
      getStatus: () => this.statusText,
      getInputNotice: () => this.inputNotice,
      getSelection: () => term.getSelection() || searchAddon.getSelectedText(),
      getForeground: (row, column) => {
        const buf = term.buffer.active;
        const cell = buf.getLine(viewportStartRow() + row)?.getCell(column);
        if (!cell) return null;
        const rgb = cell.getFgColor();
        const theme = term.options?.theme || {};
        for (let i = 0; i < ANSI_COLOR_KEYS.length; i++) {
          const themeRgb = parseHexColor(theme[ANSI_COLOR_KEYS[i]]);
          if (themeRgb !== null && themeRgb === rgb) return i;
          if (GHOSTTY_DEFAULT_PALETTE[i] === rgb) return i;
        }
        return rgb;
      },
    };

    window.__rexwebTerminals = window.__rexwebTerminals || {};
    window.__rexwebTerminals[this.blockId] = handle;
    this.diagnostics = handle;
    if (this.el.dataset.focused === "true" || !window.__rexwebTerminal) {
      this.activateTerminal();
    }

    // Intercept explicit paste events to route through Rex `paste/3`
    this.el.addEventListener(
      "paste",
      (e) => {
        e.preventDefault();
        e.stopImmediatePropagation();
        const text = e.clipboardData?.getData("text/plain");
        if (text && !this.copyMode) this.submitInput("paste", "text", text, 256 * 1024);
      },
      true
    );

    term.onData((data) => {
      if (this.phase === "disposed" || this.copyMode) return;
      const modified =
        typeof window.__rexwebApplyMobileModifiers === "function"
          ? window.__rexwebApplyMobileModifiers(data)
          : data;
      this.submitInput("input", "data", modified, 64 * 1024);
    });

    if (typeof term.onBinary === "function") {
      term.onBinary(() => this.setInputNotice("Binary terminal input is unsupported"));
    }

    this.resizeObserver = new ResizeObserver(() => {
      this.scheduleResize();
    });
    this.resizeObserver.observe(this.el);

    if (document.fonts?.ready) {
      document.fonts.ready.then(() => {
        if (this.phase === "disposed" || !this.term?.renderer) return;
        this.term.renderer.devicePixelRatio = window.devicePixelRatio || 1;
        this.term.renderer.remeasureFont?.();
        this.term.renderer.resize(this.term.cols, this.term.rows);
        this.term.renderer.render(this.term.wasmTerm, true, this.term.viewportY, this.term);
        this.scheduleResize();
      });
    }
  },

  /**
   * Rex's server-side libghostty-vt emulator is the authoritative PTY handler
   * for terminal queries (DA1/DA2/DA3, DSR/CPR, DECRQM, XTVERSION, OSC 4/10/11/12/52).
   * Drain ghostty-web's WASM response buffer without firing `onData` so Rex
   * remains the single authoritative responder and no duplicate replies occur.
   */
  suppressTerminalQueryReplies(term) {
    term.processTerminalResponses = () => {
      if (term.wasmTerm && typeof term.wasmTerm.readResponse === "function") {
        term.wasmTerm.readResponse();
      }
    };
  },

  hasActiveOverlay() {
    const workspace = this.el.closest("#rexweb-workspace");
    const overlay = document.getElementById(workspace?.dataset.overlay || "");
    return overlay?.getClientRects().length &&
      (!overlay.hasAttribute("data-mobile-overlay") || getComputedStyle(overlay).position === "fixed");
  },

  restart({ takeover = false, focusOnConnect = true } = {}) {
    if (!this.term) {
      this.pendingRestart = {
        takeover: Boolean(this.pendingRestart?.takeover || takeover),
        focusOnConnect,
      };
      return;
    }
    this.cancelRetry();
    this.closeAttempt();
    this.retryCount = 0;
    this.requestGrant(takeover, focusOnConnect);
  },

  requestGrant(takeover, focusOnConnect = true) {
    if (!this.liveViewOnline || this.phase === "disposed") return;
    this.retryExhausted = false;
    this.phase = "connecting";
    const attempt = {
      ws: null,
      receivedReady: false,
      nextSeq: 1n,
      snapshotChunks: [],
      snapshotBytes: 0,
      queue: [],
      queuedBytes: 0,
      rendering: false,
      writable: false,
      inputQueue: [],
      inputBytes: 0,
      inputInFlight: null,
      fitRetries: 0,
      focusOnConnect,
    };
    this.attempt = attempt;
    this.setStatus("Requesting grant…");
    attempt.deadline = setTimeout(() => {
      if (this.attempt === attempt) this.scheduleRetry("Terminal attachment timed out");
    }, ATTACH_TIMEOUT_MS);

    this.pushEvent(
      "request_terminal_grant",
      { host_id: this.hostId, session_id: this.sessionId, block_id: this.blockId, takeover },
      (reply) => {
        if (this.attempt !== attempt) return;
        if (reply?.grant && reply.generation) this.attach(attempt, reply);
        else if (reply?.error === "workspace_recovering") this.scheduleRetry("Workspace recovering");
        else this.endAttachment("blocked", `Auth failed: ${reply?.error || "unavailable"}`);
      }
    );
  },

  attach(attempt, { grant, generation }) {
    const scheme = window.location.protocol === "https:" ? "wss:" : "ws:";
    const ws = new WebSocket(`${scheme}//${window.location.host}/ws/terminal`, "rexweb.terminal.v1");
    ws.binaryType = "arraybuffer";
    attempt.ws = ws;
    attempt.generation = generation;
    this.setStatus("Connecting…");
    ws.addEventListener("open", () => {
      if (this.attempt !== attempt) return;
      ws.send(JSON.stringify({ type: "auth", grant }));
    });
    ws.addEventListener("message", ({ data }) => {
      if (this.attempt !== attempt) return;
      if (typeof data === "string") this.handleControlFrame(attempt, data);
      else this.handleBinaryFrame(attempt, data);
    });
    ws.addEventListener("close", ({ code, reason }) => {
      if (this.attempt !== attempt) return;
      const message = `Disconnected (${code}${reason ? `: ${reason}` : ""})`;
      if (attempt.exited) this.endAttachment("closed", this.statusText);
      else if (BLOCKED_CLOSE_CODES.has(code)) this.endAttachment("blocked", message);
      else this.scheduleRetry(message);
    });
  },

  closeAttempt() {
    clearTimeout(this.resizeTimer);
    this.resetWheelState();
    const attempt = this.attempt;
    this.attempt = null;
    if (attempt) {
      clearTimeout(attempt.deadline);
      clearTimeout(attempt.fitTimer);
      clearTimeout(attempt.pongDeadline);
      clearInterval(attempt.heartbeat);
      if (attempt.inputInFlight) this.setInputNotice("Input outcome unknown after disconnect", "outcome");
      else if (attempt.inputQueue.length) this.setInputNotice("Queued input discarded after disconnect");
      attempt.ws?.close(1000, "client_switch");
    }
    this.updatePermissionBadge();
  },

  endAttachment(phase, message) {
    this.cancelRetry();
    this.closeAttempt();
    this.retryExhausted = false;
    this.phase = phase;
    this.clearInputAvailabilityNotice();
    this.setStatus(message);
  },

  cancelRetry() {
    clearTimeout(this.retryTimer);
    this.retryTimer = null;
  },

  scheduleRetry(reason) {
    this.closeAttempt();
    this.cancelRetry();
    if (this.retryCount >= MAX_RETRIES) {
      this.endAttachment("closed", `${reason}. Use Resnapshot terminal to retry.`);
      this.retryExhausted = true;
      return;
    }
    this.phase = "recovering";
    this.setStatus(`${reason}. Reconnecting…`);
    if (!this.liveViewOnline) return;
    const delay = Math.min(5_000, 250 * 2 ** this.retryCount);
    this.retryCount++;
    this.retryTimer = setTimeout(() => this.requestGrant(false), delay * (0.8 + Math.random() * 0.4));
  },

  handleBinaryFrame(attempt, buffer) {
    let frame;
    try {
      frame = decodeBinaryFrame(buffer);
    } catch (error) {
      this.endAttachment("blocked", `Protocol error: ${error.message}`);
      return;
    }

    if (!attempt.receivedReady || frame.seq !== attempt.nextSeq) {
      this.endAttachment("blocked", "Protocol error: unexpected terminal frame sequence");
      return;
    }
    attempt.nextSeq++;

    if (frame.frameType === FRAME_SNAPSHOT && this.phase === "connecting") {
      attempt.snapshotBytes += frame.payload.byteLength;
      if (attempt.snapshotBytes > MAX_SNAPSHOT_BYTES) {
        this.endAttachment("blocked", "Snapshot exceeded 8 MiB limit");
        return;
      }
      attempt.snapshotChunks.push(frame.payload);
    } else if (frame.frameType === FRAME_OUTPUT && ["hydrating", "live"].includes(this.phase)) {
      this.enqueue(attempt, frame);
    } else {
      this.endAttachment("blocked", "Protocol error: unexpected terminal frame");
    }
  },

  handleControlFrame(attempt, raw) {
    const msg = parseControlMessage(raw);
    if (!msg) {
      this.endAttachment("blocked", "Protocol error: invalid control message");
      return;
    }
    switch (msg.type) {
      case "ready":
        if (attempt.receivedReady || msg.generation !== attempt.generation ||
            msg.protocol !== "rexweb.terminal.v1" || typeof msg.writable !== "boolean") {
          this.endAttachment("blocked", "Protocol error: invalid terminal readiness");
          return;
        }
        attempt.receivedReady = true;
        attempt.writable = msg.writable;
        this.setStatus("Receiving snapshot…");
        break;

      case "snapshot_end": {
        const seq = parseSequence(msg.seq);
        if (!attempt.receivedReady || this.phase !== "connecting" || seq === null ||
            seq !== attempt.nextSeq - 1n || msg.total_bytes !== attempt.snapshotBytes) {
          this.endAttachment("blocked", "Protocol error: invalid snapshot boundary");
          return;
        }
        this.phase = "hydrating";
        this.setStatus("Hydrating…");
        this.finishSnapshot(attempt, seq);
        break;
      }

      case "resize":
        if (["hydrating", "live"].includes(this.phase)) this.enqueue(attempt, msg);
        break;

      case "theme":
        // The browser's palette is a local presentation preference.
        break;

      case "permission": {
        const wasWritable = attempt.writable;
        attempt.writable = msg.writable === true;
        if (!attempt.writable && attempt.inputQueue.length) {
          attempt.inputQueue = [];
          attempt.inputBytes = attempt.inputInFlight?.bytes ?? 0;
          if (attempt.inputInFlight) attempt.inputInFlight.queueDiscarded = true;
          this.setInputNotice("Queued input discarded after writer lease changed");
        }
        this.updatePermissionBadge();
        if (attempt.writable && this.phase === "live") {
          this.clearInputAvailabilityNotice();
          if (!wasWritable) this.scheduleResize();
        }
        break;
      }

      case "input_result":
        if (!attempt.inputInFlight) break;
        const { bytes, queueDiscarded } = attempt.inputInFlight;
        attempt.inputBytes -= bytes;
        attempt.inputInFlight = null;
        if (msg.ok === true) {
          if (!queueDiscarded && ["input", "availability", "outcome"].includes(this.inputNoticeKind)) {
            this.setInputNotice("");
          }
          this.sendNextInput(attempt);
        } else {
          attempt.inputQueue = [];
          attempt.inputBytes = 0;
          if (msg.error === "outcome_unknown") {
            this.setInputNotice("Input outcome unknown", "outcome");
          } else if (msg.error === "read_only") {
            attempt.writable = false;
            this.updatePermissionBadge();
            this.setInputNotice("Read-only. Use Take over to type here.", "availability");
          } else {
            this.setInputNotice(`Input rejected: ${msg.error}`);
          }
        }
        this.refreshTheme();
        break;

      case "pong":
        this.retryCount = 0;
        clearTimeout(attempt.pongDeadline);
        attempt.pongDeadline = null;
        break;

      case "child_exited":
        if (["hydrating", "live"].includes(this.phase)) this.enqueue(attempt, msg);
        break;

      case "gap":
        this.scheduleRetry("Terminal output interrupted");
        break;

      case "closed":
        if (attempt.exited) this.endAttachment("closed", this.statusText);
        else if (msg.reason === "upstream_closed") this.scheduleRetry("Terminal stream interrupted");
        else this.endAttachment("closed", "Terminal stream closed");
        break;

      case "error":
        if (msg.code === "resize_failed") {
          if (msg.message === "read_only") {
            clearTimeout(attempt.fitTimer);
            attempt.fitTimer = null;
          }
          if (msg.message !== "read_only") this.setInputNotice(`Resize rejected: ${msg.message}`, "resize");
        } else if (BLOCKED_ERRORS.has(msg.code)) {
          this.endAttachment("blocked", msg.message);
        } else {
          this.scheduleRetry(msg.message || "Terminal stream error");
        }
        break;
    }
  },

  async finishSnapshot(attempt, seq) {
    try {
      const bytes = concatUint8Arrays(attempt.snapshotChunks, attempt.snapshotBytes);
      attempt.snapshotChunks = [];
      const decoded = await decodeGhosttySnapshotToVT(bytes);
      if (this.attempt !== attempt) return;

      // Fence previous render frame before resetting terminal state (without stalling in background tabs).
      scheduleFrame(() => {
        if (this.attempt !== attempt || !this.term) return;
        const prefs = readPrefs();
        this.term.options.theme = prefs.themeObj;
        this.el.style.backgroundColor = prefs.themeObj.background;
        this.term.reset();
        this.applyPrefs(prefs);
        this.applyResize(decoded);
        // Clear any recycled WASM buffer cells before writing the fresh snapshot
        this.writeTerminal("\x1b[2J\x1b[3J\x1b[H");
        this.writeTerminal(decoded.vtBytes, () => {
          if (this.attempt !== attempt) return;
          clearTimeout(attempt.deadline);
          this.phase = "live";
          this.sendAck(attempt, seq);
          this.updateHistoryBadge();
          this.setStatus("Connected");
          this.drainOutput(attempt);
          this.updatePermissionBadge();
          this.clearInputAvailabilityNotice();
          this.scheduleResize();
          this.scrollMobileToBottom?.();
          this.startHeartbeat(attempt);
          const active = document.activeElement;
          if (attempt.focusOnConnect && this.el.dataset.focused === "true" &&
              !this.hasActiveOverlay() && (active === document.body || this.el.contains(active))) {
            this.term.focus();
          }
          this.refreshTheme();
        });
      });
    } catch (error) {
      if (this.attempt === attempt) {
        this.endAttachment("blocked", `Snapshot decode failed: ${error.message}`);
      }
    }
  },

  enqueue(attempt, event) {
    attempt.queuedBytes += event.payload?.byteLength ?? 0;
    if (attempt.queuedBytes > MAX_OUTPUT_BYTES || attempt.queue.length >= MAX_QUEUED_EVENTS) {
      this.scheduleRetry("Terminal renderer buffer exceeded its limit");
      return;
    }
    attempt.queue.push(event);
    if (this.phase === "live") this.drainOutput(attempt);
  },

  drainOutput(attempt) {
    if (attempt.rendering) return;
    while (attempt.queue.length > 0) {
      const event = attempt.queue.shift();
      if (event.type === "resize") this.applyResize(event);
      else if (event.type === "child_exited") {
        attempt.exited = true;
        attempt.writable = false;
        this.clearInputAvailabilityNotice();
        this.setStatus(`Exited (${event.exit_code})`);
        this.updatePermissionBadge();
      } else {
        // Coalesce consecutive already-queued output frames (up to 64 KiB) ahead of any
        // control event so multi-chunk TUI redraws (e.g. AGY) are applied atomically in one tick.
        const chunks = [event.payload];
        let batchBytes = event.payload.byteLength;
        let lastSeq = event.seq;
        while (
          attempt.queue.length > 0 &&
          attempt.queue[0].frameType === FRAME_OUTPUT &&
          batchBytes + attempt.queue[0].payload.byteLength <= 64 * 1024
        ) {
          const next = attempt.queue.shift();
          chunks.push(next.payload);
          batchBytes += next.payload.byteLength;
          lastSeq = next.seq;
        }
        const payload = chunks.length === 1 ? chunks[0] : concatUint8Arrays(chunks, batchBytes);
        attempt.rendering = true;
        this.writeTerminal(payload, () => {
          if (this.attempt !== attempt) return;
          attempt.queuedBytes -= batchBytes;
          attempt.rendering = false;
          this.sendAck(attempt, lastSeq);
          this.updateHistoryBadge();
          this.drainOutput(attempt);
        });
        return;
      }
    }
  },

  writeTerminal(data, callback) {
    if (!this.term) return;
    try {
      this.term.write(data, rendererCompletion(callback));
      this.searchAddon?.invalidate?.();
    } catch {
      if (this.attempt) this.attempt.rendering = false;
      this.scheduleRetry("Terminal renderer error");
      return;
    }
  },

  sendAck(attempt, seq) {
    if (attempt.ws.readyState === WebSocket.OPEN) {
      attempt.ws.send(JSON.stringify({ type: "ack", seq: seq.toString() }));
    }
  },

  startHeartbeat(attempt) {
    attempt.heartbeat = setInterval(() => {
      if (attempt.ws.readyState !== WebSocket.OPEN || attempt.pongDeadline) return;
      attempt.ws.send(JSON.stringify({ type: "ping" }));
      attempt.pongDeadline = setTimeout(() => {
        if (this.attempt === attempt && !attempt.exited) this.scheduleRetry("Terminal heartbeat timed out");
      }, HEARTBEAT_TIMEOUT_MS);
    }, HEARTBEAT_INTERVAL_MS);
  },

  submitInput(type, key, value, limit) {
    const attempt = this.attempt;
    if (attempt?.exited) {
      this.setInputAvailabilityNotice("Input skipped because the terminal process exited.");
      return;
    }
    if (this.phase !== "live" || attempt?.ws?.readyState !== WebSocket.OPEN) {
      const message = ["blocked", "closed"].includes(this.phase)
        ? "Input skipped because the terminal is disconnected."
        : "Input skipped while the terminal connects.";
      this.setInputAvailabilityNotice(message);
      return;
    }
    if (!attempt.writable) {
      this.setInputAvailabilityNotice("Read-only. Use Take over to type here.");
      return;
    }
    if (value.length > limit) {
      this.setInputNotice("Terminal input exceeded its size limit");
      return;
    }
    const bytes = encoder.encode(value).byteLength;
    if (bytes > limit) {
      this.setInputNotice("Terminal input exceeded its size limit");
      return;
    }
    if (attempt.inputBytes + bytes > 256 * 1024) {
      this.setInputNotice("Terminal input queue is full");
      return;
    }
    const last = attempt.inputQueue.at(-1);
    if (type === "input" && last?.type === "input" && last.bytes + bytes <= limit) {
      last.value += value;
      last.bytes += bytes;
    } else {
      if (attempt.inputQueue.length >= MAX_PENDING_INPUTS) {
        this.setInputNotice("Terminal input queue is full");
        return;
      }
      attempt.inputQueue.push({ type, key, value, bytes });
    }
    attempt.inputBytes += bytes;
    this.sendNextInput(attempt);
  },

  sendNextInput(attempt) {
    if (attempt.inputInFlight || !attempt.inputQueue.length ||
        !attempt.writable || attempt.ws.readyState !== WebSocket.OPEN) return;

    const entry = attempt.inputQueue.shift();
    const message = JSON.stringify({ type: entry.type, [entry.key]: entry.value });
    if (attempt.ws.bufferedAmount + encoder.encode(message).byteLength > MAX_WS_BUFFERED_BYTES) {
      attempt.inputQueue = [];
      attempt.inputBytes = 0;
      this.setInputNotice("Terminal input queue is full");
      return;
    }
    attempt.ws.send(message);
    attempt.inputInFlight = entry;
  },

  setInputAvailabilityNotice(text) {
    if (this.inputNoticeKind !== "outcome") this.setInputNotice(text, "availability");
  },

  clearInputAvailabilityNotice() {
    if (this.inputNoticeKind === "availability") this.setInputNotice("");
  },

  queryPaneEl(attr) {
    const local = this.el?.parentElement?.querySelector?.(`[${attr}]`);
    if (local) return local;
    if (typeof document === "undefined" || typeof document.querySelector !== "function") return null;
    const escaped =
      typeof CSS !== "undefined" && typeof CSS.escape === "function"
        ? CSS.escape(this.blockId)
        : String(this.blockId).replace(/["\\]/g, "\\$&");
    return document.querySelector(`[${attr}="${escaped}"]`);
  },

  setInputNotice(text, kind = "input") {
    this.inputNotice = text;
    this.inputNoticeKind = text ? kind : null;
    const notice = this.queryPaneEl("data-pane-notice");
    if (notice) {
      notice.textContent = text;
      notice.title = text;
    }
  },

  applyPrefs(prefs = readPrefs()) {
    if (!this.term) return;
    this.term.options.fontSize = prefs.fontSize;
    this.term.options.fontFamily = prefs.fontFamily;
    this.term.options.cursorStyle = prefs.cursorStyle;
    this.term.options.cursorBlink = prefs.cursorBlink;
    this.preferredTheme = prefs.themeObj;
    this.refreshTheme();
    this.scheduleResize();
  },

  refreshTheme() {
    const attempt = this.attempt;
    if (this.phase !== "live" || !attempt || attempt.exited || attempt.inputInFlight || attempt.inputQueue.length) return;
    if (THEME_COLORS.some((key) => this.term.options.theme[key] !== this.preferredTheme[key])) {
      this.restart({ focusOnConnect: false });
    }
  },

  applyResize({ cols, rows, owner, cell_width_px, cell_height_px }) {
    if (!Number.isInteger(cols) || cols < 1 || cols > 1000 ||
        !Number.isInteger(rows) || rows < 1 || rows > 1000) return;
    // A delayed initial resize can arrive after the first fit request.
    if (this.phase === "live" && this.attempt?.writable) this.retryFit(this.attempt);
    if (this.term.cols !== cols || this.term.rows !== rows) this.term.resize(cols, rows);
    this.setSize(cols, rows);
    this.scrollMobileToBottom?.();
    const badge = this.queryPaneEl("data-pane-size");
    if (badge) {
      const ownerText = typeof owner === "string" ? `Rex size owner: ${owner}` : "Rex terminal size";
      const pixels = Number.isInteger(cell_width_px) && cell_width_px > 0 &&
        Number.isInteger(cell_height_px) && cell_height_px > 0
        ? ` (${cell_width_px}×${cell_height_px} px per cell)` : "";
      badge.title = ownerText + pixels;
    }
  },

  scheduleResize() {
    clearTimeout(this.resizeTimer);
    const attempt = this.attempt;
    if (this.phase !== "live" || !attempt?.writable) return;
    clearTimeout(attempt.fitTimer);
    attempt.fitTimer = null;
    attempt.fitRetries = 0;
    this.resizeTimer = setTimeout(() => {
      if (this.attempt === attempt) this.sendFitResize(attempt);
    }, RESIZE_DEBOUNCE_MS);
  },

  retryFit(attempt) {
    // Rex may have another size owner. Never keep competing for the PTY.
    if (attempt.fitTimer || attempt.fitRetries >= MAX_FIT_RETRIES) return;
    attempt.fitTimer = setTimeout(() => {
      attempt.fitTimer = null;
      if (this.attempt !== attempt || this.phase !== "live") return;
      attempt.fitRetries++;
      this.sendFitResize(attempt);
    }, FIT_RETRY_MS * (attempt.fitRetries + 1));
  },

  sendFitResize(attempt) {
    if (!attempt.writable || attempt.ws.readyState !== WebSocket.OPEN) return;
    const dims = this.fitAddon.proposeDimensions();
    if (!dims?.cols || !dims.rows) return this.retryFit(attempt);
    const cols = Math.max(20, Math.min(300, dims.cols));
    const rows = Math.max(5, Math.min(120, dims.rows));
    if (cols === this.term.cols && rows === this.term.rows) return;
    const payload = { type: "resize", cols, rows };
    const metrics = this.term?.renderer?.getMetrics?.();
    if (metrics) {
      const cw = Math.round(metrics.width);
      const ch = Math.round(metrics.height);
      if (Number.isInteger(cw) && cw >= 1 && cw <= 256) payload.cell_width_px = cw;
      if (Number.isInteger(ch) && ch >= 1 && ch <= 256) payload.cell_height_px = ch;
    }
    attempt.ws.send(JSON.stringify(payload));
    this.retryFit(attempt);
  },

  updated() {
    if (this.statusText) this.setStatus(this.statusText);
  },

  setStatus(text) {
    this.statusText = text;
    const state =
      text === "Connected"
        ? "connected"
        : text === "Connecting…" ||
            text === "Requesting grant…" ||
            text === "Receiving snapshot…" ||
            text === "Hydrating…" ||
            text.includes("Reconnecting")
          ? "connecting"
          : "error";

    const badge = this.queryPaneEl("data-pane-status");
    if (badge) {
      badge.textContent = text;
      badge.dataset.paneState = state;
    }

    const dot = this.queryPaneEl("data-pane-dot");
    if (dot) {
      dot.dataset.paneState = state;
    }
  },

  setSize(cols, rows) {
    const badge = this.queryPaneEl("data-pane-size");
    if (badge) badge.textContent = `${cols}×${rows}`;
  },

  updateHistoryBadge() {
    const badge = this.queryPaneEl("data-pane-history");
    if (badge && this.term) {
      const limit = this.term.options.scrollback;
      const scrollbackLines = Math.max(0, this.term.buffer.normal.length - this.term.rows);
      badge.hidden = limit === 0 || scrollbackLines < limit;
    }
  },

  updatePermissionBadge() {
    const badge = this.queryPaneEl("data-pane-ro");
    if (badge) {
      badge.hidden = this.phase !== "live" || this.attempt?.exited || this.attempt?.writable !== false;
    }
  },
};
