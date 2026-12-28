import test from "node:test";
import assert from "node:assert/strict";
import { barAt, nextBar, placeTooltip, timeFormatter, TooltipState } from "./usage_chart.js";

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

test("the zone is named when the clocks change within a bar, with one hour format", () => {
  const plain = (text) => text.replace(/\s/g, " ").replace("So.,", "So,");
  const berlin = (kind) => timeFormatter(kind, "de-DE", "Europe/Berlin");
  const span = (format, from, to) => plain(format.span(from, to));
  // The hour from 2 to 3 comes twice.
  const autumn = (hour, minute = "00") => `2026-10-25T${hour}:${minute}:00Z`;
  assert.equal(span(berlin("hour"), autumn("00"), autumn("01")), "So, 02:00 MESZ – 02:00 MEZ");
  assert.equal(span(berlin("minute"), autumn("00", "58"), autumn("01")), "02:58 MESZ – 02:00 MEZ");
  assert.equal(span(berlin("second"), autumn("00", "59"), autumn("01")), "02:59:00 MESZ – 02:00:00 MEZ");
  assert.equal(span(berlin("hour"), autumn("01"), autumn("02")), "So, 02:00 MEZ – 03:00 MEZ");
  assert.equal(span(berlin("hour"), autumn("02"), autumn("03")), "So, 03:00 – 04:00");
  assert.equal(span(berlin("hour"), "2026-03-29T00:00:00Z", "2026-03-29T01:00:00Z"), "So, 01:00 MEZ – 03:00 MESZ");
  assert.equal(berlin("minute").time(autumn("08")), "09:00");

  const english = timeFormatter("hour", "en-US", "America/New_York");
  assert.match(span(english, "2026-11-01T05:00:00Z", "2026-11-01T06:00:00Z"), /^Sun,? 1:00 AM EDT – 1:00 AM EST$/);
  assert.match(span(english, "2026-11-01T06:00:00Z", "2026-11-01T07:00:00Z"), /^Sun,? 1:00 AM EST – 2:00 AM EST$/);
  assert.match(span(english, "2026-11-01T07:00:00Z", "2026-11-01T08:00:00Z"), /^Sun,? 2:00 AM – 3:00 AM$/);
});

test("in the hour that comes twice each bar names its zone, so no two have the same label", () => {
  const plain = (text) => text.replace(/\s/g, " ");
  const at = (time) => Date.parse(`2026-10-25T${time}Z`);
  // In Berlin the clocks go from 3:00 back to 2:00 at 01:00 UTC.
  const [repeated, change, over] = [at("00:00:00"), at("01:00:00"), at("02:00:00")];
  for (const [locale, summer, winter] of [["de-DE", "MESZ", "MEZ"], ["en-US", "GMT+2", "GMT+1"]]) {
    for (const [kind, seconds] of [["minute", 120], ["second", 10]]) {
      const format = timeFormatter(kind, locale, "Europe/Berlin");
      const labels = new Set();
      let bars = 0;
      for (let start = at("00:00:00") - 3_600_000; start < at("03:00:00"); start += seconds * 1000) {
        const stop = start + seconds * 1000;
        const [from, to] = [start, stop].map((time) => new Date(time).toISOString());
        const label = plain(format.span(from, to));
        const zones = label.match(/MESZ|MEZ|GMT\+\d/g) || [];
        const expected = start < repeated || start >= over ? []
          : start >= change ? [winter, winter]
          : stop === change ? [summer, winter] : [summer, summer];
        assert.deepEqual(zones, expected, label);
        // The same for a time below the chart.
        assert.deepEqual(plain(format.time(from)).match(/MESZ|MEZ|GMT\+\d/g) || [], expected.slice(0, 1), label);
        labels.add(label);
        bars++;
      }
      assert.equal(labels.size, bars);
    }
  }

  const german = timeFormatter("minute", "de-DE", "Europe/Berlin");
  assert.equal(plain(german.span("2026-10-25T00:10:00Z", "2026-10-25T00:12:00Z")), "02:10 MESZ – 02:12 MESZ");
  assert.equal(plain(german.span("2026-10-25T01:10:00Z", "2026-10-25T01:12:00Z")), "02:10 MEZ – 02:12 MEZ");
  // In spring no time comes twice.
  assert.equal(german.span("2026-03-29T01:10:00Z", "2026-03-29T01:12:00Z"), "03:10 – 03:12");
  // Here the clocks change by half an hour.
  const island = timeFormatter("minute", "en-US", "Australia/Lord_Howe");
  assert.match(plain(island.span("2026-04-04T14:40:00Z", "2026-04-04T14:42:00Z")), /1:40.*GMT\+11.*1:42.*GMT\+11/);
  assert.match(plain(island.span("2026-04-04T15:10:00Z", "2026-04-04T15:12:00Z")), /1:40.*GMT\+10:30.*1:42.*GMT\+10:30/);
  assert.doesNotMatch(island.span("2026-04-04T14:20:00Z", "2026-04-04T14:22:00Z"), /GMT/);
});

test("the tooltip belongs to the pointer's bar, else to the focused one", () => {
  const state = new TooltipState();
  assert.equal(state.shown, null);
  state.focus("a");
  assert.equal(state.shown, "a");
  state.point("b");
  assert.equal(state.shown, "b");
  state.point(null);
  assert.equal(state.shown, "a");
  state.blur();
  assert.equal(state.shown, null);
});

test("Escape closes the tooltip of the pointer and of the focus", () => {
  const dismissed = () => {
    const state = new TooltipState();
    state.focus("a");
    state.point("b");
    state.dismiss();
    assert.equal(state.shown, null);
    return state;
  };

  // The pointer still moves within its bar, then goes to another one and away.
  let state = dismissed();
  state.point("b");
  assert.equal(state.shown, null);
  state.point("c");
  assert.equal(state.shown, "c");
  state.point("b");
  assert.equal(state.shown, "b");
  state.point(null);
  assert.equal(state.shown, null);

  // A key brings back the tooltip of the focus.
  state = dismissed();
  state.key();
  assert.equal(state.shown, "a");

  // So does a new focus, but leaving the chart doesn't open that of the pointer.
  state = dismissed();
  state.blur();
  assert.equal(state.shown, null);
  state.point(null);
  state.focus("a");
  assert.equal(state.shown, "a");
});
