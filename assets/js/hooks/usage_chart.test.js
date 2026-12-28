import test from "node:test";
import assert from "node:assert/strict";
import { barAt, nextBar, placeTooltip, timeFormatter } from "./usage_chart.js";

test("arrow keys, Home and End move between bars and stop at the ends", () => {
  assert.equal(nextBar({ key: "ArrowLeft" }, 5, 30), 4);
  assert.equal(nextBar({ key: "ArrowRight" }, 5, 30), 6);
  assert.equal(nextBar({ key: "ArrowLeft" }, 0, 30), 0);
  assert.equal(nextBar({ key: "ArrowRight" }, 29, 30), 29);
  assert.equal(nextBar({ key: "Home" }, 5, 30), 0);
  assert.equal(nextBar({ key: "End" }, 5, 30), 29);
});

test("other keys and combinations stay with the browser", () => {
  for (const key of ["ArrowUp", "ArrowDown", "Tab", "Enter", "Escape", "a"]) {
    assert.equal(nextBar({ key }, 5, 30), null);
  }
  for (const modifier of ["altKey", "ctrlKey", "metaKey", "shiftKey"]) {
    assert.equal(nextBar({ key: "ArrowLeft", [modifier]: true }, 5, 30), null);
  }
});

test("the pointer picks the bar of its column, also above it, and none beside the plot", () => {
  const plot = { left: 100, width: 300 };
  assert.equal(barAt(100, plot, 30), 0);
  assert.equal(barAt(109.9, plot, 30), 0);
  assert.equal(barAt(110, plot, 30), 1);
  assert.equal(barAt(399.9, plot, 30), 29);
  assert.equal(barAt(400, plot, 30), 29);
  assert.equal(barAt(99, plot, 30), null);
  assert.equal(barAt(401, plot, 30), null);
  assert.equal(barAt(100, { left: 100, width: 0 }, 30), null);
  assert.equal(barAt(100, plot, 0), null);
});

test("the tooltip stands right of its bar, else left, and never leaves its bounds", () => {
  const bounds = { left: 0, top: 0, right: 350, bottom: 600 };
  const tip = { width: 160, height: 150 };
  assert.deepEqual(placeTooltip({ left: 50, right: 60, top: 20 }, tip, bounds), { left: 68, top: 20 });
  assert.deepEqual(placeTooltip({ left: 300, right: 310, top: 20 }, tip, bounds), { left: 132, top: 20 });
  // No room on either side.
  assert.deepEqual(placeTooltip({ left: 160, right: 190, top: 20 }, tip, bounds), { left: 190, top: 20 });
  assert.deepEqual(placeTooltip({ left: 50, right: 60, top: 500 }, tip, bounds), { left: 68, top: 450 });
  assert.deepEqual(placeTooltip({ left: 50, right: 60, top: -80 }, tip, bounds), { left: 68, top: 0 });

  // Every bar of a narrow drawer.
  for (let left = 0; left < 340; left += 5) {
    const place = placeTooltip({ left, right: left + 10, top: 20 }, tip, bounds);
    assert.ok(place.left >= 0 && place.left + tip.width <= 350, `${left}`);
  }
  // Wider than the drawer: its start is what counts.
  assert.equal(placeTooltip({ left: 50, right: 60, top: 0 }, { width: 500, height: 10 }, bounds).left, 0);
});

test("times are in the time zone and language of the browser", () => {
  const start = "2026-12-28T13:20:00Z";
  const stop = "2026-12-28T13:22:00Z";
  // Some versions of ICU put a narrow space before "PM".
  const plain = (text) => text.replace(/\s/g, " ");
  const berlin = (kind) => timeFormatter(kind, "de-DE", "Europe/Berlin");
  assert.equal(berlin("minute").time(start), "14:20");
  assert.equal(berlin("minute").span(start, stop), "14:20 – 14:22");
  assert.equal(berlin("second").span(start, "2026-12-28T13:20:10Z"), "14:20:00 – 14:20:10");
  assert.equal(berlin("hour").time("2026-12-28T13:00:00Z"), "14:00");
  assert.match(berlin("hour").span("2026-12-28T13:00:00Z", "2026-12-28T14:00:00Z"), /^Mo\.?, 14:00 – 15:00$/);
  const kolkata = timeFormatter("minute", "en-US", "Asia/Kolkata");
  assert.equal(plain(kolkata.span(start, stop)), "6:50 PM – 6:52 PM");
});
