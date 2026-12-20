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
    clearAltNumpad: TerminalHook.clearAltNumpad,
    copySelectionAndExit: () => {},
    altNumpadDigits: "",
    altNumpadTimer: null,
  };

  return {
    ctx,
    options,
    sent,
    handle: (event) => TerminalHook.handleTerminalKey.call(ctx, event),
    handleKeyUp: (event) => TerminalHook.handleTerminalKeyUp.call(ctx, event),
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

test("sends CSI Z for Shift+Tab and lets plain Tab fall through to ghostty-web", () => {
  const { handle, sent } = makeHook();
  let stopped = false;

  assert.equal(
    handle({
      key: "Tab",
      code: "Tab",
      altKey: false,
      ctrlKey: false,
      metaKey: false,
      shiftKey: true,
      stopPropagation() {
        stopped = true;
      },
    }),
    true
  );
  assert.equal(stopped, true);
  assert.deepEqual(sent, ["\x1b[Z"]);

  assert.equal(
    handle({
      key: "Tab",
      code: "Tab",
      altKey: false,
      ctrlKey: false,
      metaKey: false,
      shiftKey: false,
      stopPropagation() {},
    }),
    false
  );
  assert.deepEqual(sent, ["\x1b[Z"]);
});

test("composes AltGr+126 on numpad into tilde on keyup", async () => {
  const { handle, handleKeyUp, sent } = makeHook();

  for (const digit of ["1", "2", "6"]) {
    assert.equal(
      handle({
        key: digit,
        code: `Numpad${digit}`,
        altKey: true,
        ctrlKey: true,
        metaKey: false,
        shiftKey: false,
        getModifierState: (m) => m === "AltGraph",
        stopPropagation() {},
      }),
      true
    );
  }
  assert.deepEqual(sent, []);

  handleKeyUp({ key: "AltGraph", code: "AltRight" });
  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.deepEqual(sent, ["~"]);
});

test("does not duplicate Alt+126 when OS beforeinput already delivered the character", async () => {
  const { ctx, handle, handleKeyUp, sent } = makeHook();

  for (const digit of ["1", "2", "6"]) {
    assert.equal(
      handle({
        key: digit,
        code: `Numpad${digit}`,
        altKey: true,
        ctrlKey: false,
        metaKey: false,
        shiftKey: false,
        stopPropagation() {},
      }),
      true
    );
  }

  handleKeyUp({ key: "Alt", code: "AltLeft" });
  // Simulate OS-synthesized beforeinput arriving before the deferred fallback runs
  ctx.clearAltNumpad();
  sent.push("~");

  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.deepEqual(sent, ["~"]);
});

test("leaves top-row Alt+Digit untouched and cancels pending Alt+Numpad on other keys", async () => {
  const { handle, handleKeyUp, sent } = makeHook();

  assert.equal(
    handle({
      key: "1",
      code: "Digit1",
      altKey: true,
      ctrlKey: false,
      metaKey: false,
      shiftKey: false,
      stopPropagation() {},
    }),
    false
  );

  handle({
    key: "1",
    code: "Numpad1",
    altKey: true,
    ctrlKey: false,
    metaKey: false,
    shiftKey: false,
    stopPropagation() {},
  });
  handle({
    key: "Escape",
    code: "Escape",
    altKey: true,
    ctrlKey: false,
    metaKey: false,
    shiftKey: false,
    stopPropagation() {},
  });
  handleKeyUp({ key: "Alt", code: "AltLeft" });

  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.deepEqual(sent, []);
});
