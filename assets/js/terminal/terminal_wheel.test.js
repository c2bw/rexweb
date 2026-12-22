import test from "node:test";
import assert from "node:assert/strict";
import { TerminalHook } from "./terminal_hook.js";

function makeWheelHook({
  phase = "live",
  writable = true,
  copyMode = false,
  alternate = false,
  mouseTracking = false,
  mode1006 = true,
  mode1007 = true,
  mode1 = false,
  cols = 80,
  rows = 24,
  cellHeight = 20,
} = {}) {
  const sent = [];
  const canvas = {
    getBoundingClientRect: () => ({ left: 0, top: 0, width: cols * 10, height: rows * cellHeight }),
  };

  const hook = {
    ...TerminalHook,
    phase,
    copyMode,
    el: {
      querySelector: (selector) => (selector === "canvas" ? canvas : null),
    },
    attempt: {
      writable,
      ws: { readyState: WebSocket.OPEN },
    },
    term: {
      cols,
      rows,
      hasMouseTracking: () => mouseTracking,
      renderer: { getMetrics: () => ({ width: 10, height: cellHeight }) },
      wasmTerm: {
        isAlternateScreen: () => alternate,
        getMode: (mode) => {
          if (mode === 1006) return mode1006;
          if (mode === 1007) return mode1007;
          if (mode === 1) return mode1;
          return false;
        },
      },
    },
    submitInput(type, key, value) {
      sent.push({ type, key, value });
    },
  };
  hook.resetWheelState();

  return {
    hook,
    sent,
    wheel: (event) => hook.handleTerminalWheel(event),
  };
}

test("sends SGR mouse wheel instead of arrow keys in alternate screen with mouse tracking", () => {
  const { wheel, sent } = makeWheelHook({
    alternate: true,
    mouseTracking: true,
    mode1006: true,
  });

  const handledUp = wheel({
    deltaY: -100,
    deltaX: 0,
    deltaMode: 0,
    clientX: 45,
    clientY: 65,
    shiftKey: false,
    altKey: false,
    ctrlKey: false,
    timeStamp: 1000,
  });
  assert.equal(handledUp, true);
  assert.deepEqual(sent, [{ type: "input", key: "data", value: "\x1b[<64;5;4M\x1b[<64;5;4M" }]);

  const handledDown = wheel({
    deltaY: 100,
    deltaX: 0,
    deltaMode: 0,
    clientX: 45,
    clientY: 65,
    shiftKey: false,
    altKey: false,
    ctrlKey: false,
    timeStamp: 1050,
  });
  assert.equal(handledDown, true);
  assert.equal(sent.length, 2);
  assert.equal(sent[1].value, "\x1b[<65;5;4M\x1b[<65;5;4M");
});

test("falls back to X10 wheel encoding when mouse tracking is active without SGR 1006", () => {
  const { wheel, sent } = makeWheelHook({
    alternate: true,
    mouseTracking: true,
    mode1006: false,
  });

  assert.equal(
    wheel({
      deltaY: -40,
      deltaX: 0,
      deltaMode: 0,
      clientX: 15,
      clientY: 25,
      timeStamp: 1000,
    }),
    true
  );
  // button 64 + 32 = 96 ('`'), col 2 + 32 = 34 ('"'), row 2 + 32 = 34 ('"')
  assert.deepEqual(sent, [{ type: "input", key: "data", value: '\x1b[M`""' }]);
});

test("accumulates precision trackpad deltas, resets on reversal/idle, and caps burst size", () => {
  const { wheel, sent } = makeWheelHook({
    alternate: true,
    mouseTracking: true,
    mode1006: true,
  });

  // Two small nudges below 40px threshold accumulate before firing 1 wheel event
  assert.equal(wheel({ deltaY: -15, deltaMode: 0, clientX: 5, clientY: 5, timeStamp: 1000 }), true);
  assert.equal(sent.length, 0);
  assert.equal(wheel({ deltaY: -15, deltaMode: 0, clientX: 5, clientY: 5, timeStamp: 1020 }), true);
  assert.equal(sent.length, 0);
  assert.equal(wheel({ deltaY: -15, deltaMode: 0, clientX: 5, clientY: 5, timeStamp: 1040 }), true);
  assert.deepEqual(sent, [{ type: "input", key: "data", value: "\x1b[<64;1;1M" }]);

  // Reversing direction clears the -5px remainder and responds immediately
  assert.equal(wheel({ deltaY: 40, deltaMode: 0, clientX: 5, clientY: 5, timeStamp: 1060 }), true);
  assert.equal(sent.length, 2);
  assert.equal(sent[1].value, "\x1b[<65;1;1M");

  // Huge flick caps at 5 wheel events in a single write
  assert.equal(wheel({ deltaY: -1000, deltaMode: 0, clientX: 5, clientY: 5, timeStamp: 1400 }), true);
  assert.equal(sent.length, 3);
  assert.equal(sent[2].value, "\x1b[<64;1;1M".repeat(5));
});

test("supports DOM_DELTA_LINE (Firefox) and horizontal mouse wheel (buttons 66/67)", () => {
  const { wheel, sent } = makeWheelHook({
    alternate: true,
    mouseTracking: true,
    mode1006: true,
  });

  // Single-line Firefox wheel click still emits 1 event immediately
  assert.equal(wheel({ deltaY: -1, deltaX: 0, deltaMode: 1, clientX: 5, clientY: 5, timeStamp: 1000 }), true);
  assert.deepEqual(sent, [{ type: "input", key: "data", value: "\x1b[<64;1;1M" }]);

  // Horizontal scroll emits button 66 (left) / 67 (right)
  assert.equal(wheel({ deltaY: 0, deltaX: -40, deltaMode: 0, clientX: 5, clientY: 5, timeStamp: 1020 }), true);
  assert.equal(wheel({ deltaY: 0, deltaX: 40, deltaMode: 0, clientX: 5, clientY: 5, timeStamp: 1040 }), true);
  assert.equal(sent[1].value, "\x1b[<66;1;1M");
  assert.equal(sent[2].value, "\x1b[<67;1;1M");
});

test("lets Shift+wheel bypass mouse tracking on primary screen to scroll local scrollback", () => {
  const { wheel, sent } = makeWheelHook({
    alternate: false,
    mouseTracking: true,
    mode1006: true,
  });

  assert.equal(
    wheel({ deltaY: -100, deltaMode: 0, clientX: 5, clientY: 5, shiftKey: true, timeStamp: 1000 }),
    false
  );
  assert.deepEqual(sent, []);

  assert.equal(
    wheel({ deltaY: -100, deltaMode: 0, clientX: 5, clientY: 5, shiftKey: false, timeStamp: 1020 }),
    true
  );
  assert.equal(sent.length, 1);
  assert.equal(sent[0].value, "\x1b[<64;1;1M\x1b[<64;1;1M");
});

test("honors DEC mode 1007 and DECCKM in alternate screen without mouse tracking", () => {
  const disabled = makeWheelHook({
    alternate: true,
    mouseTracking: false,
    mode1007: false,
  });
  assert.equal(disabled.wheel({ deltaY: -100, deltaMode: 0, timeStamp: 1000 }), true);
  assert.deepEqual(disabled.sent, []);

  const normalCursor = makeWheelHook({
    alternate: true,
    mouseTracking: false,
    mode1007: true,
    mode1: false,
  });
  assert.equal(normalCursor.wheel({ deltaY: -90, deltaMode: 0, timeStamp: 1000 }), true);
  assert.deepEqual(normalCursor.sent, [{ type: "input", key: "data", value: "\x1b[A\x1b[A\x1b[A" }]);

  const appCursor = makeWheelHook({
    alternate: true,
    mouseTracking: false,
    mode1007: true,
    mode1: true,
  });
  assert.equal(appCursor.wheel({ deltaY: 60, deltaMode: 0, timeStamp: 1000 }), true);
  assert.deepEqual(appCursor.sent, [{ type: "input", key: "data", value: "\x1bOB\x1bOB" }]);
});

test("does not send PTY input in Copy Mode or read-only panes, and falls through on primary screen", () => {
  const copyAlt = makeWheelHook({ alternate: true, mouseTracking: true, copyMode: true });
  assert.equal(copyAlt.wheel({ deltaY: -100, deltaMode: 0, timeStamp: 1000 }), true);
  assert.deepEqual(copyAlt.sent, []);

  const copyPrimary = makeWheelHook({ alternate: false, mouseTracking: true, copyMode: true });
  assert.equal(copyPrimary.wheel({ deltaY: -100, deltaMode: 0, timeStamp: 1000 }), false);
  assert.deepEqual(copyPrimary.sent, []);

  const readOnlyAlt = makeWheelHook({ alternate: true, mouseTracking: true, writable: false });
  assert.equal(readOnlyAlt.wheel({ deltaY: -100, deltaMode: 0, timeStamp: 1000 }), true);
  assert.deepEqual(readOnlyAlt.sent, []);

  const primaryPlain = makeWheelHook({ alternate: false, mouseTracking: false });
  assert.equal(primaryPlain.wheel({ deltaY: -100, deltaMode: 0, timeStamp: 1000 }), false);
  assert.deepEqual(primaryPlain.sent, []);
});
