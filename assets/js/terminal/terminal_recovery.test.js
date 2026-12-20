import test from "node:test";
import assert from "node:assert/strict";
import { TerminalHook } from "./terminal_hook.js";

function pane(t) {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const sent = [];
  const hook = {
    ...TerminalHook,
    phase: "live",
    liveViewOnline: true,
    retryCount: 0,
    attempt: {
      writable: true, inputQueue: [], fitRetries: 0,
      ws: { readyState: WebSocket.OPEN, send: data => sent.push(JSON.parse(data)), close() {} },
    },
    term: { cols: 120, rows: 40, resize(cols, rows) { Object.assign(this, { cols, rows }); } },
    fitAddon: { proposeDimensions: () => ({ cols: 120, rows: 40 }) },
    setSize() {},
    setStatus(text) { this.statusText = text; },
    updatePermissionBadge() {},
    clearInputAvailabilityNotice() {},
  };
  return { hook, sent, tick: ms => t.mock.timers.tick(ms) };
}

test("late 80x24 metadata triggers a bounded refit without a page resize", t => {
  const { hook, sent, tick } = pane(t);
  globalThis.document = { querySelector: () => null };
  t.after(() => { delete globalThis.document; });
  hook.sendFitResize(hook.attempt);
  assert.equal(sent.length, 0);
  hook.applyResize({ cols: 80, rows: 24 });
  tick(750);
  assert.deepEqual(sent, [{ type: "resize", cols: 120, rows: 40 }]);
  tick(1500);
  tick(5000);
  assert.equal(sent.length, 2);
});

test("fit retries unavailable measurements and stops when Rex matches", t => {
  const { hook, sent, tick } = pane(t);
  hook.term.cols = 80;
  hook.fitAddon.proposeDimensions = () => null;
  hook.scheduleResize();
  tick(150);
  hook.fitAddon.proposeDimensions = () => ({ cols: 120, rows: 40 });
  tick(750);
  hook.term.cols = 120;
  tick(1500);
  assert.equal(sent.length, 1);
});

test("pending fit cannot resize after losing the writer lease", t => {
  const { hook, sent, tick } = pane(t);
  hook.term.cols = 80;
  hook.sendFitResize(hook.attempt);
  hook.attempt.writable = false;
  tick(750);
  assert.equal(sent.length, 1);
});

test("upstream EOF requests a fresh grant unless the child exited", t => {
  const { hook, tick } = pane(t);
  const grants = [];
  hook.requestGrant = takeover => grants.push(takeover);
  const eof = JSON.stringify({ type: "closed", reason: "upstream_closed" });
  hook.handleControlFrame(hook.attempt, eof);
  assert.equal(hook.phase, "recovering");
  tick(500);
  assert.deepEqual(grants, [false]);
  hook.attempt = { exited: true, inputQueue: [] };
  hook.statusText = "Exited (0)";
  hook.handleControlFrame(hook.attempt, eof);
  tick(5000);
  assert.equal(hook.phase, "closed");
  assert.equal(hook.statusText, "Exited (0)");
  assert.deepEqual(grants, [false]);
});

test("late input success preserves the warning for discarded queued input", t => {
  const { hook } = pane(t);
  globalThis.document = { querySelector: () => null };
  t.after(() => { delete globalThis.document; });
  hook.refreshTheme = () => {};
  const attempt = hook.attempt;
  attempt.inputInFlight = { bytes: 1 };
  attempt.inputQueue.push({ bytes: 2 });
  attempt.inputBytes = 3;
  hook.handleControlFrame(attempt, JSON.stringify({ type: "permission", writable: false }));
  hook.handleControlFrame(attempt, JSON.stringify({ type: "input_result", ok: true }));
  assert.equal(attempt.inputBytes, 0);
  assert.equal(attempt.inputQueue.length, 0);
  assert.match(hook.inputNotice, /Queued input discarded/);
});
