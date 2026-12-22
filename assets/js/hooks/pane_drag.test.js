import test from "node:test";
import assert from "node:assert/strict";
import { PaneDragHook, computePaneDropZone } from "./pane_drag.js";

test("computePaneDropZone distinguishes edge zones and center swap zone", () => {
  const rect = { left: 100, top: 50, width: 200, height: 100 };

  assert.equal(computePaneDropZone(rect, 200, 100), "center");
  assert.equal(computePaneDropZone(rect, 110, 100), "left");
  assert.equal(computePaneDropZone(rect, 290, 100), "right");
  assert.equal(computePaneDropZone(rect, 200, 60), "top");
  assert.equal(computePaneDropZone(rect, 200, 140), "bottom");
  assert.equal(computePaneDropZone({ left: 0, top: 0, width: 0, height: 0 }, 0, 0), "center");
});

function makeEl(attrs = {}, rect = { left: 0, top: 0, width: 200, height: 100 }) {
  const classes = new Set(attrs.classes || []);
  const dataset = { ...(attrs.dataset || {}) };
  const el = {
    dataset,
    parent: null,
    children: [],
    classList: {
      add: (c) => classes.add(c),
      remove: (c) => classes.delete(c),
      contains: (c) => classes.has(c),
    },
    getBoundingClientRect: () => rect,
    matches: (selector) => {
      if (selector === ".rex-pane") return classes.has("rex-pane");
      if (selector === ".rex-pane-dragging") return classes.has("rex-pane-dragging");
      if (selector === "[data-pane-drag-handle]") return "paneDragHandle" in dataset;
      if (selector === "[data-pane-drop-target]") return "paneDropTarget" in dataset;
      if (selector === "[data-pane-new-tab-drop]") return "paneNewTabDrop" in dataset;
      if (selector === "[data-window-id]") return "windowId" in dataset;
      if (selector === "[data-drop-zone]") return "dropZone" in dataset;
      if (selector === "[data-pane-drop-active]") return "paneDropActive" in dataset;
      if (selector.includes("button")) return Boolean(attrs.interactive);
      return false;
    },
    closest(selector) {
      let cur = this;
      while (cur) {
        if (cur.matches(selector)) return cur;
        cur = cur.parent;
      }
      return null;
    },
    contains(other) {
      let cur = other;
      while (cur) {
        if (cur === this) return true;
        cur = cur.parent;
      }
      return false;
    },
    querySelectorAll(selector) {
      const out = [];
      const walk = (node) => {
        for (const child of node.children) {
          if (child.matches(selector)) out.push(child);
          walk(child);
        }
      };
      walk(this);
      return out;
    },
  };
  return el;
}

function attach(parent, child) {
  child.parent = parent;
  parent.children.push(child);
  return child;
}

function setupStage() {
  const listeners = new Map();
  const pushed = [];
  const stage = makeEl({ dataset: { activeWindowId: "win-1" } });
  stage.addEventListener = (type, fn) => listeners.set(type, fn);
  stage.removeEventListener = (type) => listeners.delete(type);

  const tab1 = attach(stage, makeEl({ dataset: { windowId: "win-1" } }));
  const tab2 = attach(stage, makeEl({ dataset: { windowId: "win-2" } }));
  const newTabBtn = attach(stage, makeEl({ dataset: { paneNewTabDrop: "true" } }));

  const pane1 = attach(
    stage,
    makeEl({ classes: ["rex-pane"], dataset: { paneDropTarget: "b1" } }, { left: 0, top: 0, width: 200, height: 100 })
  );
  const header1 = attach(pane1, makeEl({ dataset: { paneDragHandle: "b1" } }));
  const closeBtn1 = attach(header1, makeEl({ interactive: true }));

  const pane2 = attach(
    stage,
    makeEl({ classes: ["rex-pane"], dataset: { paneDropTarget: "b2" } }, { left: 200, top: 0, width: 200, height: 100 })
  );

  const hook = {
    ...PaneDragHook,
    el: stage,
    pushEvent: (name, payload) => pushed.push({ name, payload }),
  };
  hook.mounted();

  const dispatch = (type, event) => {
    const ev = {
      defaultPrevented: false,
      preventDefault() {
        this.defaultPrevented = true;
      },
      dataTransfer: {
        data: {},
        setData(k, v) {
          this.data[k] = v;
        },
      },
      ...event,
    };
    listeners.get(type)?.(ev);
    return ev;
  };

  return { stage, tab1, tab2, newTabBtn, pane1, header1, closeBtn1, pane2, pushed, dispatch, hook };
}

test("PaneDragHook pushes drop_pane for center swap and edge moves", () => {
  const { header1, pane1, pane2, pushed, dispatch } = setupStage();

  dispatch("dragstart", { target: header1 });
  assert.equal(pane1.classList.contains("rex-pane-dragging"), true);

  const over = dispatch("dragover", { target: pane2, clientX: 300, clientY: 50 });
  assert.equal(over.defaultPrevented, true);
  assert.equal(pane2.dataset.dropZone, "center");

  dispatch("drop", { target: pane2, clientX: 300, clientY: 50 });
  assert.deepEqual(pushed, [{ name: "drop_pane", payload: { block_id: "b1", target_block_id: "b2", zone: "center" } }]);
  assert.equal(pane2.dataset.dropZone, undefined);
  assert.equal(pane1.classList.contains("rex-pane-dragging"), false);

  // Edge drop (left)
  dispatch("dragstart", { target: header1 });
  dispatch("dragover", { target: pane2, clientX: 210, clientY: 50 });
  assert.equal(pane2.dataset.dropZone, "left");
  dispatch("drop", { target: pane2, clientX: 210, clientY: 50 });
  assert.deepEqual(pushed[1], {
    name: "drop_pane",
    payload: { block_id: "b1", target_block_id: "b2", zone: "left" },
  });
});

test("PaneDragHook pushes move_pane_to_new_window on + Tab and move_pane_to_window on other tabs", () => {
  const { header1, tab1, tab2, newTabBtn, pushed, dispatch } = setupStage();

  // Drop on + Tab
  dispatch("dragstart", { target: header1 });
  const overNew = dispatch("dragover", { target: newTabBtn });
  assert.equal(overNew.defaultPrevented, true);
  assert.equal(newTabBtn.dataset.paneDropActive, "true");
  dispatch("drop", { target: newTabBtn });
  assert.deepEqual(pushed, [{ name: "move_pane_to_new_window", payload: { block_id: "b1" } }]);
  assert.equal(newTabBtn.dataset.paneDropActive, undefined);

  // Drop on active tab is ignored; drop on another tab moves pane into it
  dispatch("dragstart", { target: header1 });
  const overSame = dispatch("dragover", { target: tab1 });
  assert.equal(overSame.defaultPrevented, false);

  const overOther = dispatch("dragover", { target: tab2 });
  assert.equal(overOther.defaultPrevented, true);
  assert.equal(tab2.dataset.paneDropActive, "true");
  dispatch("drop", { target: tab2 });
  assert.deepEqual(pushed[1], {
    name: "move_pane_to_window",
    payload: { block_id: "b1", window_id: "win-2" },
  });
});

test("PaneDragHook cancels drag from header buttons and ignores tab drags", () => {
  const { closeBtn1, tab1, pane2, pushed, dispatch } = setupStage();

  const btnDrag = dispatch("dragstart", { target: closeBtn1 });
  assert.equal(btnDrag.defaultPrevented, true);
  dispatch("drop", { target: pane2, clientX: 300, clientY: 50 });
  assert.deepEqual(pushed, []);

  // Tab drag should not be intercepted by PaneDragHook
  const tabDrag = dispatch("dragstart", { target: tab1 });
  assert.equal(tabDrag.defaultPrevented, false);
  const tabOverPane = dispatch("dragover", { target: pane2, clientX: 300, clientY: 50 });
  assert.equal(tabOverPane.defaultPrevented, false);
});
