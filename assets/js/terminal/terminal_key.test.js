import test from "node:test";
import assert from "node:assert/strict";
import { KeyEncoderOption } from "ghostty-web";
import { TerminalHook } from "./terminal_hook.js";

function makeHook({ mode1036 = true, mode66 = false, selection = "" } = {}) {
  const options = new Map();
  const sent = [];

  const ctx = {
    term: {
      getSelection: () => selection,
      wasmTerm: {
        getMode: (mode) => (mode === 1036 ? mode1036 : mode === 66 ? mode66 : false),
      },
      inputHandler: {
        encoder: {
          setOption: (opt, val) => options.set(opt, val),
        },
      },
    },
    sendInputFn: (data) => sent.push(data),
    handleCopyShortcut: TerminalHook.handleCopyShortcut,
    copySelectionAndExit: () => {},
  };

  return {
    ctx,
    options,
    sent,
    handle: (event) => TerminalHook.handleTerminalKey.call(ctx, event),
  };
}

test("syncs ALT_ESC_PREFIX from DEC mode 1036 and lets ghostty-web encode Alt+m", () => {
  const { handle, options, sent } = makeHook({ mode1036: true });
  const handled = handle({
    key: "m",
    code: "KeyM",
    altKey: true,
    ctrlKey: false,
    metaKey: false,
    shiftKey: false,
    stopPropagation() {},
  });

  assert.equal(handled, false);
  assert.equal(options.get(KeyEncoderOption.ALT_ESC_PREFIX), true);
  assert.deepEqual(sent, []);
});

test("handles macOS Option+M non-ASCII key as ESC m when DEC mode 1036 is active", () => {
  const { handle, sent } = makeHook({ mode1036: true });
  let stopped = false;
  const handled = handle({
    key: "µ",
    code: "KeyM",
    altKey: true,
    ctrlKey: false,
    metaKey: false,
    shiftKey: false,
    stopPropagation() {
      stopped = true;
    },
  });

  assert.equal(handled, true);
  assert.equal(stopped, true);
  assert.deepEqual(sent, ["\x1bm"]);
});

test("preserves uppercase for Alt+Shift+M", () => {
  const { handle, sent } = makeHook({ mode1036: true });
  const handled = handle({
    key: "M",
    code: "KeyM",
    altKey: true,
    ctrlKey: false,
    metaKey: false,
    shiftKey: true,
    stopPropagation() {},
  });

  assert.equal(handled, true);
  assert.deepEqual(sent, ["\x1bM"]);
});

test("does not intercept AltGraph or when DEC mode 1036 is disabled", () => {
  const altGr = makeHook({ mode1036: true });
  assert.equal(
    altGr.handle({
      key: "€",
      code: "KeyE",
      altKey: true,
      ctrlKey: false,
      metaKey: false,
      shiftKey: false,
      getModifierState: (m) => m === "AltGraph",
      stopPropagation() {},
    }),
    false
  );
  assert.deepEqual(altGr.sent, []);

  const disabled = makeHook({ mode1036: false });
  assert.equal(
    disabled.handle({
      key: "µ",
      code: "KeyM",
      altKey: true,
      ctrlKey: false,
      metaKey: false,
      shiftKey: false,
      stopPropagation() {},
    }),
    false
  );
  assert.equal(disabled.options.get(KeyEncoderOption.ALT_ESC_PREFIX), false);
  assert.deepEqual(disabled.sent, []);
});
