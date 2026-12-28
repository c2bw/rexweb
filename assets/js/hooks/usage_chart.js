/**
 * The interactive part of the usage chart, which the server draws as SVG: a tooltip for
 * mouse, touch and keyboard, and times in the browser's time zone and language.
 *
 * The server sends new numbers every few seconds. The tooltip belongs to a bar's time, not
 * to its element or place, so it stays with that bar.
 */

const TOOLTIP_GAP = 8;
const HALF_DAY = 12 * 60 * 60 * 1000;

/** The index of the bar to go to, or null if the key isn't for the chart. */
export function nextBar(event, index, count) {
  if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return null;
  switch (event.key) {
    case "ArrowLeft": return Math.max(0, index - 1);
    case "ArrowRight": return Math.min(count - 1, index + 1);
    case "Home": return 0;
    case "End": return count - 1;
    default: return null;
  }
}

/** The index of the bar whose column holds this x, or null beside the plot. */
export function barAt(x, { left, width }, count) {
  if (!count || !width || x < left || x > left + width) return null;
  return Math.min(count - 1, Math.floor(((x - left) / width) * count));
}

/** Where the tooltip goes. All values are in pixels from the same corner. */
export function placeTooltip(bar, tip, bounds) {
  let left = bar.right + TOOLTIP_GAP;
  if (left + tip.width > bounds.right) left = bar.left - TOOLTIP_GAP - tip.width;
  if (left < bounds.left) left = bounds.right - tip.width;
  return {
    left: Math.max(bounds.left, left),
    top: Math.max(bounds.top, Math.min(bar.top, bounds.bottom - tip.height)),
  };
}

/** `kind` is "second", "minute" or "hour". Without a time zone it is that of the browser. */
export function timeFormatter(kind, locale, timeZone) {
  const formatter = (options) => new Intl.DateTimeFormat(locale, { timeZone, ...options });
  // With "numeric", some languages write "2:00" but "Mon, 02:00".
  const { hourCycle } = formatter({ hour: "numeric" }).resolvedOptions();
  const clock = { hour: hourCycle.startsWith("h2") ? "2-digit" : "numeric", minute: "2-digit" };
  if (kind === "second") clock.second = "2-digit";
  // These go back a day, so the tooltip names it.
  const day = kind === "hour" ? { weekday: "short" } : {};
  const time = formatter(clock);
  const start = formatter({ ...day, ...clock });
  // Where the clocks change, "02:00 – 02:00" would be an hour, and an hour comes twice.
  const zone = { timeZoneName: "short" };
  const [zonedStart, zonedTime] = [formatter({ ...day, ...clock, ...zone }), formatter({ ...clock, ...zone })];
  const offset = offsets(timeZone);
  // Whether the clocks show the same time again, before or after they are put back.
  const twice = (date) => {
    const here = offset(date);
    return [-HALF_DAY, HALF_DAY].some((away) => {
      const there = offset(new Date(date.getTime() + away));
      return there !== here && offset(new Date(date.getTime() + here - there)) === there;
    });
  };
  return {
    time: (iso) => {
      const date = new Date(iso);
      return (twice(date) ? zonedTime : time).format(date);
    },
    span: (...ends) => {
      const [from, to] = ends.map((iso) => new Date(iso));
      return offset(from) === offset(to) && !twice(from)
        ? `${start.format(from)} – ${time.format(to)}`
        : `${zonedStart.format(from)} – ${zonedTime.format(to)}`;
    },
  };
}

/** A function that says how many milliseconds local time is ahead of UTC at a date. */
function offsets(timeZone) {
  // Always in English, to read the number in "GMT-03:30". "GMT" alone is zero.
  const format = new Intl.DateTimeFormat("en-US", { timeZone, timeZoneName: "longOffset" });
  return (date) => {
    const { value } = format.formatToParts(date).find(({ type }) => type === "timeZoneName");
    const [, sign, hours, minutes, seconds = 0] = value.match(/([+-])(\d+):(\d+)(?::(\d+))?/) || [];
    if (!sign) return 0;
    return (sign === "-" ? -1000 : 1000) * (hours * 3600 + minutes * 60 + Number(seconds));
  };
}

/**
 * Which bar has the tooltip: the one under the pointer, else the focused one. Bars are
 * known by their time.
 */
export class TooltipState {
  pointed = null;
  focused = null;
  // What Escape closed. Each stays closed until its pointer or focus moves.
  #dismissed = { pointed: null, focused: null };

  get shown() {
    const by = this.pointed === null ? "focused" : "pointed";
    return this[by] === this.#dismissed[by] ? null : this[by];
  }

  point(start) {
    if (start === this.pointed) return;
    this.pointed = start;
    this.#dismissed.pointed = null;
  }

  focus(start) {
    this.focused = start;
  }

  blur() {
    this.focused = null;
    this.#dismissed.focused = null;
  }

  /** A key moves the focus, so the pointer no longer counts. */
  key() {
    this.point(null);
    this.#dismissed.focused = null;
  }

  dismiss() {
    this.#dismissed = { pointed: this.pointed, focused: this.focused };
  }
}

function element(tag, text, className) {
  const node = document.createElement(tag);
  if (text) node.textContent = text;
  if (className) node.className = className;
  return node;
}

export const UsageChartHook = {
  mounted() {
    this.state = new TooltipState();
    this.range = this.el.dataset.range;

    this.tip = element("div", "", "rex-usage-tooltip");
    this.tip.hidden = true;
    // The first Escape clicks this, see `KeymapHook`.
    this.tip.addEventListener("click", () => {
      this.state.dismiss();
      this.render();
    });
    this.el.querySelector("#token-usage-tooltip").append(this.tip);

    this.onPointer = (event) => {
      const plot = event.target.closest?.("[data-usage-plot]");
      const mouse = event.pointerType === "mouse";
      // A finger that only moves scrolls, or goes on where it touched the plot.
      if (!plot && !mouse && event.type === "pointermove") return;
      const bars = this.bars();
      const index = plot && !plot.closest("[inert]")
        ? barAt(event.clientX, plot.getBoundingClientRect(), bars.length)
        : null;
      this.point(index === null ? null : bars[index].dataset.start);
    };
    this.onPointerLeave = (event) => {
      if (event.pointerType === "mouse") this.point(null);
    };
    this.onPointerDownOutside = (event) => {
      if (!this.el.contains(event.target)) this.point(null);
    };
    // A click would move the focus, and with it keep the tooltip open.
    this.onMouseDown = (event) => {
      if (event.target.closest?.("[data-usage-plot]")) event.preventDefault();
    };
    this.onFocusIn = (event) => {
      const bar = event.target.closest?.("[data-usage-bar]");
      if (!bar) return;
      this.state.focus(bar.dataset.start);
      this.render();
    };
    this.onFocusOut = () => {
      this.state.blur();
      this.render();
    };
    this.onKeyDown = (event) => {
      const bars = this.bars();
      const index = bars.indexOf(event.target);
      if (index < 0) return;
      const next = nextBar(event, index, bars.length);
      if (next === null) return;
      event.preventDefault();
      this.state.key();
      bars[next].focus({ preventScroll: true });
      this.render();
    };

    this.listeners = {
      pointermove: this.onPointer,
      pointerdown: this.onPointer,
      pointerleave: this.onPointerLeave,
      mousedown: this.onMouseDown,
      focusin: this.onFocusIn,
      focusout: this.onFocusOut,
      keydown: this.onKeyDown,
    };
    for (const [name, listener] of Object.entries(this.listeners)) {
      this.el.addEventListener(name, listener);
    }
    document.addEventListener("pointerdown", this.onPointerDownOutside);
    this.localize();
  },

  beforeUpdate() {
    this.focusedBefore = this.el.contains(document.activeElement) ? this.state.focused : null;
  },

  updated() {
    if (this.el.dataset.range !== this.range) {
      this.range = this.el.dataset.range;
      this.state.point(null);
      this.focusedBefore = null;
    }
    this.localize();
    if (this.focusedBefore) {
      // The oldest bar leaves the chart when a new one begins.
      const bar = this.bar(this.focusedBefore) || this.bars()[0];
      if (bar && bar !== document.activeElement) bar.focus({ preventScroll: true });
      this.state.focus(bar && document.activeElement === bar ? bar.dataset.start : null);
    }
    this.focusedBefore = null;
    this.render();
  },

  destroyed() {
    for (const [name, listener] of Object.entries(this.listeners)) {
      this.el.removeEventListener(name, listener);
    }
    document.removeEventListener("pointerdown", this.onPointerDownOutside);
  },

  bars() {
    return Array.from(this.el.querySelectorAll("[data-usage-bar]"));
  },

  bar(start) {
    return this.bars().find((bar) => bar.dataset.start === start);
  },

  point(start) {
    if (start === this.state.pointed) return;
    this.state.point(start);
    this.render();
  },

  // The server's version comes back with each update of the page.
  localize() {
    const kind = this.el.querySelector("[data-usage-plot]")?.dataset.usageKind;
    this.format = kind ? timeFormatter(kind) : null;
    if (!this.format) return;
    for (const time of this.el.querySelectorAll("time[data-usage-time]")) {
      time.textContent = this.format.time(time.dateTime);
    }
    for (const bar of this.bars()) {
      bar.setAttribute("aria-label", this.span(bar) + bar.dataset.summary);
    }
  },

  span(bar) {
    return this.format ? this.format.span(bar.dataset.start, bar.dataset.stop) : bar.dataset.span;
  },

  render() {
    const bars = this.bars();
    const start = this.state.shown;
    const shown = bars.find((bar) => bar.dataset.start === start && !bar.closest("[inert]"));
    const stop = bars.find((bar) => bar.dataset.start === this.state.focused) || bars.at(-1);
    for (const bar of bars) {
      bar.setAttribute("tabindex", bar === stop && !bar.closest("[inert]") ? "0" : "-1");
      bar.toggleAttribute("data-active", bar === shown);
    }
    this.tip.hidden = !shown;
    this.tip.toggleAttribute("data-escape-dismiss", Boolean(shown));
    if (!shown) return;
    this.fill(shown);
    this.place(shown);
  },

  fill(bar) {
    const details = JSON.parse(bar.dataset.details);
    const rows = element("dl");
    for (const [harness, name, usage] of details.rows) {
      const label = element("dt");
      const mark = element("span", "", "rex-usage-mark");
      mark.dataset.usageHarness = harness;
      label.append(mark, name);
      rows.append(label, element("dd", usage));
    }
    const sums = element("dl", "", details.rows.length ? "rex-usage-tooltip-total" : "");
    for (const [name, value] of [
      ["Total", details.total],
      ["New input", details.input],
      ["Output", details.output],
      ["Cache reads", details.cache_read],
    ]) {
      sums.append(element("dt", name), element("dd", value));
    }
    const span = element("p", this.span(bar) + (details.so_far ? ", so far" : ""));
    this.tip.replaceChildren(span, ...(details.rows.length ? [rows] : []), sums);
  },

  place(bar) {
    const origin = this.el.getBoundingClientRect();
    const plot = bar.closest("[data-usage-plot]").getBoundingClientRect();
    const column = bar.querySelector(".rex-usage-hit").getBoundingClientRect();
    const visible = (this.el.closest("[data-preserve-scroll]") || document.body).getBoundingClientRect();
    const { left, top } = placeTooltip(
      { left: column.left - origin.left, right: column.right - origin.left, top: plot.top - origin.top },
      { width: this.tip.offsetWidth, height: this.tip.offsetHeight },
      {
        left: 0,
        right: origin.width,
        top: visible.top - origin.top,
        bottom: visible.bottom - origin.top,
      },
    );
    this.tip.style.left = `${left}px`;
    this.tip.style.top = `${top}px`;
  },
};
