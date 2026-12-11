import test from "node:test";
import assert from "node:assert/strict";
import { createMobileToolbarEngine } from "./mobile_keyboard.js";

test("mobile toolbar encodes special keys and resets latched modifiers", () => {
  const engine = createMobileToolbarEngine();
  assert.equal(engine.encodeKey("Esc"), "\x1b");
  assert.equal(engine.encodeKey("Tab"), "\t");
  assert.equal(engine.encodeKey("ArrowUp"), "\x1b[A");
  assert.equal(engine.encodeKey("Interrupt"), "\x03");

  engine.toggleModifier("Ctrl");
  assert.deepEqual(engine.state(), { ctrl: true, alt: false });
  assert.equal(engine.encodeKey("c"), "\x03");
  assert.deepEqual(engine.state(), { ctrl: false, alt: false });

  engine.toggleModifier("Alt");
  assert.equal(engine.encodeKey("b"), "\x1bb");
  assert.deepEqual(engine.state(), { ctrl: false, alt: false });

  engine.toggleModifier("Ctrl");
  engine.toggleModifier("Alt");
  engine.reset();
  assert.deepEqual(engine.state(), { ctrl: false, alt: false });
});
