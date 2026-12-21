import test from "node:test";
import assert from "node:assert/strict";
import {
  DEFAULT_BINDINGS,
  RESERVED_SHORTCUTS,
  createKeymapEngine,
  detectConflicts,
  detectContext,
  mergeBindingsWithOverrides,
  normalizeKeyEvent,
} from "./keymap.js";

test("normalizeKeyEvent formats ASCII, Ctrl/Alt, arrows, F-keys, and Unicode", () => {
  assert.equal(normalizeKeyEvent({ key: "a" }), "a");
  assert.equal(normalizeKeyEvent({ key: "p", ctrlKey: true, shiftKey: true }), "Ctrl+Shift+P");
  assert.equal(normalizeKeyEvent({ key: "d", altKey: true, shiftKey: true }), "Alt+Shift+D");
  assert.equal(normalizeKeyEvent({ key: "ArrowUp" }), "ArrowUp");
  assert.equal(normalizeKeyEvent({ key: "F5" }), "F5");
  assert.equal(normalizeKeyEvent({ key: "日" }), "日");
});

test("IME composition events are never intercepted", () => {
  const engine = createKeymapEngine(DEFAULT_BINDINGS);
  assert.deepEqual(
    engine.handleKeyDown({ key: "p", ctrlKey: true, shiftKey: true, isComposing: true }, "terminal"),
    { handled: false }
  );
  assert.deepEqual(
    engine.handleKeyDown({ key: "d", altKey: true, shiftKey: true, keyCode: 229 }, "terminal"),
    { handled: false }
  );
});

test("shortcuts never fire in password fields or copy/palette contexts", () => {
  const engine = createKeymapEngine(DEFAULT_BINDINGS);
  const pwd = { tagName: "INPUT", type: "password" };
  assert.equal(detectContext(pwd), "password");
  assert.deepEqual(
    engine.handleKeyDown({ key: "p", ctrlKey: true, shiftKey: true }, "password"),
    { handled: false }
  );
  assert.deepEqual(
    engine.handleKeyDown({ key: "d", altKey: true, shiftKey: true }, "copy"),
    { handled: false }
  );
  assert.deepEqual(
    engine.handleKeyDown({ key: "d", altKey: true, shiftKey: true }, "palette"),
    { handled: false }
  );
});

test("browser-reserved shortcuts are never captured", () => {
  const engine = createKeymapEngine(DEFAULT_BINDINGS);
  assert.equal(RESERVED_SHORTCUTS.has("Ctrl+W"), true);
  assert.deepEqual(engine.handleKeyDown({ key: "w", ctrlKey: true }, "terminal"), {
    handled: false,
  });
  assert.deepEqual(engine.handleKeyDown({ key: "F12" }, "terminal"), { handled: false });
});

test("prefix sequence mode activates, dispatches, cancels on Escape, and times out", () => {
  const engine = createKeymapEngine(DEFAULT_BINDINGS, { prefixTimeoutMs: 1000 });
  assert.deepEqual(
    engine.handleKeyDown({ key: "x", ctrlKey: true, shiftKey: true }, "terminal", 100),
    { handled: true, mode: "prefix" }
  );
  assert.equal(engine.isPrefixActive(500), true);
  assert.deepEqual(engine.handleKeyDown({ key: "d" }, "terminal", 600), {
    handled: true,
    actionId: "pane.split_right",
    mode: "normal",
  });
  assert.equal(engine.isPrefixActive(700), false);

  // Escape cancels prefix
  engine.handleKeyDown({ key: "x", ctrlKey: true, shiftKey: true }, "terminal", 1000);
  assert.deepEqual(engine.handleKeyDown({ key: "Escape" }, "terminal", 1100), {
    handled: true,
    mode: "normal",
  });

  // Timeout clears prefix so normal input reaches terminal
  engine.handleKeyDown({ key: "x", ctrlKey: true, shiftKey: true }, "terminal", 2000);
  assert.deepEqual(engine.handleKeyDown({ key: "d" }, "terminal", 3500), { handled: false });
});

test("repeat suppression prevents duplicate non-repeatable actions while allowing resize/focus repeat", () => {
  const engine = createKeymapEngine(DEFAULT_BINDINGS);
  assert.deepEqual(
    engine.handleKeyDown({ key: "d", altKey: true, shiftKey: true, repeat: true }, "terminal"),
    { handled: true, suppressedRepeat: true }
  );
  assert.deepEqual(engine.handleKeyDown({ key: "=", altKey: true, repeat: true }, "terminal"), {
    handled: true,
    actionId: "pane.resize_grow",
  });
});

test("default bindings have zero conflicts and conflict detector catches duplicates", () => {
  assert.deepEqual(detectConflicts(DEFAULT_BINDINGS), []);
  const dup = [
    { combo: "Alt+Shift+D", actionId: "pane.split_right", prefix: null },
    { combo: "Alt+Shift+D", actionId: "pane.zoom", prefix: null },
  ];
  assert.equal(detectConflicts(dup).length, 1);
});

test("mergeBindingsWithOverrides applies valid overrides and ignores reserved browser shortcuts", () => {
  const merged = mergeBindingsWithOverrides(DEFAULT_BINDINGS, {
    "workspace.undo_close": "Alt+Shift+U",
    "window.create": "Ctrl+W",
    "pane.zoom": "ctrl+r",
  });
  const undo = merged.find((b) => b.actionId === "workspace.undo_close" && b.prefix === null);
  const winCreate = merged.find((b) => b.actionId === "window.create" && b.prefix === null);
  const zoom = merged.find((b) => b.actionId === "pane.zoom" && b.prefix === null);
  assert.equal(undo.combo, "Alt+Shift+U");
  assert.equal(winCreate.combo, "Alt+Shift+T");
  assert.equal(zoom.combo, "Alt+Shift+Z");

  // Prefix 'u' dispatches workspace.undo_close
  const engine = createKeymapEngine(DEFAULT_BINDINGS, { prefixTimeoutMs: 1000 });
  engine.handleKeyDown({ key: "x", ctrlKey: true, shiftKey: true }, "terminal", 100);
  assert.deepEqual(engine.handleKeyDown({ key: "u" }, "terminal", 200), {
    handled: true,
    actionId: "workspace.undo_close",
    mode: "normal",
  });

  // Override takes precedence when reusing another action's default combo
  const overrideReused = mergeBindingsWithOverrides(DEFAULT_BINDINGS, {
    "pane.zoom": "Alt+Shift+D",
  });
  const reusedEngine = createKeymapEngine(overrideReused);
  assert.deepEqual(
    reusedEngine.handleKeyDown({ key: "d", altKey: true, shiftKey: true }, "terminal"),
    { handled: true, actionId: "pane.zoom" }
  );
});
