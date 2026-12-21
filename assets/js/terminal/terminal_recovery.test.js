import { requestAnimationFrame as rendererFrame } from "./frame.js";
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

test("drainOutput acknowledges writes in hidden tabs without waiting for requestAnimationFrame", t => {
  const { hook, sent, tick } = pane(t);
  const written = [];
  let rafCalled = false;
  globalThis.document = { hidden: true, querySelector: () => null };
  globalThis.requestAnimationFrame = () => { rafCalled = true; return 1; };
  t.after(() => {
    delete globalThis.document;
    delete globalThis.requestAnimationFrame;
  });

  hook.term.write = (data, done) => { written.push(data); rendererFrame(done); };
  hook.updateHistoryBadge = () => {};
  hook.attempt.queue = [{ frameType: 2, seq: 7n, payload: new Uint8Array([65, 66]) }];
  hook.attempt.queuedBytes = 2;
  hook.attempt.rendering = false;

  hook.drainOutput(hook.attempt);
  assert.equal(written.length, 1);
  assert.equal(rafCalled, false);
  assert.equal(sent.length, 0);

  tick(0);
  assert.deepEqual(sent, [{ type: "ack", seq: "7" }]);
  assert.equal(hook.attempt.queuedBytes, 0);
  assert.equal(hook.attempt.rendering, false);
});

test("writeTerminal falls back when requestAnimationFrame stalls in an occluded window", t => {
  const { hook, tick } = pane(t);
  let rafCb = null;
  let canceledId = null;
  let completions = 0;
  globalThis.document = { hidden: false };
  globalThis.requestAnimationFrame = cb => { rafCb = cb; return 42; };
  globalThis.cancelAnimationFrame = id => { canceledId = id; };
  t.after(() => {
    delete globalThis.document;
    delete globalThis.requestAnimationFrame;
    delete globalThis.cancelAnimationFrame;
  });

  hook.term.write = (_, done) => rendererFrame(done);
  hook.writeTerminal("hello", () => { completions++; });
  assert.equal(completions, 0);
  assert.equal(typeof rafCb, "function");

  tick(100);
  assert.equal(completions, 1);
  assert.equal(canceledId, 42);

  // If the browser later fires the stale rAF callback, it must not double-ack.
  rafCb();
  assert.equal(completions, 1);
});

test("writeTerminal uses requestAnimationFrame when visible and cancels the fallback timer", t => {
  const { hook, tick } = pane(t);
  let rafCb = null;
  let completions = 0;
  globalThis.document = { hidden: false };
  globalThis.requestAnimationFrame = cb => { rafCb = cb; return 7; };
  globalThis.cancelAnimationFrame = () => {};
  t.after(() => {
    delete globalThis.document;
    delete globalThis.requestAnimationFrame;
    delete globalThis.cancelAnimationFrame;
  });

  hook.term.write = (_, done) => rendererFrame(done);
  hook.writeTerminal("hello", () => { completions++; });
  rafCb();
  assert.equal(completions, 1);

  tick(200);
  assert.equal(completions, 1);
});

test("visibilitychange recovers retry-exhausted panes without restarting exited or blocked panes", t => {
  const { hook } = pane(t);
  const restarts = [];
  const grants = [];
  hook.restart = opts => restarts.push(opts);
  hook.requestGrant = (takeover, focus) => grants.push({ takeover, focus });
  globalThis.document = { hidden: false };
  t.after(() => { delete globalThis.document; });

  hook.retryCount = 6;
  hook.scheduleRetry("Browser failed to acknowledge terminal output in time");
  assert.equal(hook.phase, "closed");
  assert.equal(hook.retryExhausted, true);
  assert.match(hook.statusText, /Use Resnapshot terminal to retry/);

  hook.handleVisibilityChange();
  assert.deepEqual(restarts, [{ focusOnConnect: false }]);

  // Blocked panes require operator action and must not auto-restart on tab focus.
  hook.endAttachment("blocked", "Auth failed");
  hook.handleVisibilityChange();
  assert.equal(restarts.length, 1);

  // Exited panes must not auto-restart on tab focus.
  hook.endAttachment("closed", "Exited (0)");
  hook.handleVisibilityChange();
  assert.equal(restarts.length, 1);

  // Recovering panes waiting on backoff reconnect immediately when visible.
  hook.retryCount = 0;
  hook.scheduleRetry("Terminal output interrupted");
  assert.equal(hook.phase, "recovering");
  hook.handleVisibilityChange();
  assert.deepEqual(grants, [{ takeover: false, focus: false }]);
});

test("sendFitResize includes validated cell pixel metrics when renderer metrics exist", t => {
  const { hook, sent } = pane(t);
  hook.term.cols = 80;
  hook.term.rows = 24;
  hook.term.renderer = { getMetrics: () => ({ width: 8.4, height: 17.6 }) };
  hook.sendFitResize(hook.attempt);
  assert.deepEqual(sent, [
    { type: "resize", cols: 120, rows: 40, cell_width_px: 8, cell_height_px: 18 },
  ]);
});

test("writeTerminal catches WASM write exceptions instead of wedging attempt.rendering", t => {
  const { hook } = pane(t);
  const attempt = hook.attempt;
  hook.term.write = () => {
    throw new Error("RuntimeError: memory access out of bounds");
  };
  attempt.rendering = true;
  hook.writeTerminal("boom", () => {});
  assert.equal(attempt.rendering, false);
  assert.equal(hook.attempt, null);
  assert.equal(hook.phase, "recovering");
});

test("no ACK until the renderer schedules completion, even after the fallback interval", t => {
  const { hook, sent, tick } = pane(t);
  let complete;
  hook.term.write = (_, done) => { complete = done; };
  hook.updateHistoryBadge = () => {};
  hook.attempt.queue = [{ frameType: 2, seq: 11n, payload: new Uint8Array([65]) }];
  hook.attempt.queuedBytes = 1;
  hook.drainOutput(hook.attempt);
  tick(5000);
  assert.deepEqual(sent, []);
  complete();
  assert.deepEqual(sent, [{ type: "ack", seq: "11" }]);
});
