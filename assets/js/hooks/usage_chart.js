/**
 * The interactive part of the usage chart, which the server draws as SVG: a tooltip for
 * mouse, touch and keyboard, and times in the browser's time zone and language.
 *
 * The server sends new numbers every few seconds. The tooltip belongs to a bar's time, not
 * to its element or place, so it stays with that bar.
 */

const TOOLTIP_GAP = 8;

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
  const clock = { hour: "numeric", minute: "2-digit", timeZone };
  if (kind === "second") clock.second = "2-digit";
  const time = new Intl.DateTimeFormat(locale, clock);
  // These go back a day, so the tooltip names it.
  const start = kind === "hour" ? new Intl.DateTimeFormat(locale, { weekday: "short", ...clock }) : time;
  return {
    time: (iso) => time.format(new Date(iso)),
    span: (from, to) => `${start.format(new Date(from))} – ${time.format(new Date(to))}`,
  };
}

function element(tag, text, className) {
  const node = document.createElement(tag);
  if (text) node.textContent = text;
  if (className) node.className = className;
  return node;
}

export const UsageChartHook = {
  mounted() {
    // Times of bars, such as the one under the pointer.
    this.pointed = null;
    this.focused = null;
    this.dismissed = null;
    this.range = this.el.dataset.range;

    this.tip = element("div", "", "rex-usage-tooltip");
    this.tip.hidden = true;
    // The first Escape clicks this, see `KeymapHook`.
    this.tip.addEventListener("click", () => {
      this.dismissed = this.shown();
      this.pointed = null;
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
      this.focused = bar.dataset.start;
      this.render();
    };
    this.onFocusOut = () => {
      this.focused = null;
      this.dismissed = null;
      this.render();
    };
    this.onKeyDown = (event) => {
      const bars = this.bars();
      const index = bars.indexOf(event.target);
      if (index < 0) return;
      const next = nextBar(event, index, bars.length);
      if (next === null) return;
      event.preventDefault();
      this.pointed = null;
      this.dismissed = null;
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
    this.focusedBefore = this.el.contains(document.activeElement) ? this.focused : null;
  },

  updated() {
    if (this.el.dataset.range !== this.range) {
      this.range = this.el.dataset.range;
      this.pointed = null;
      this.focusedBefore = null;
    }
    this.localize();
    if (this.focusedBefore) {
      // The oldest bar leaves the chart when a new one begins.
      const bar = this.bar(this.focusedBefore) || this.bars()[0];
      if (bar && bar !== document.activeElement) bar.focus({ preventScroll: true });
      this.focused = bar && document.activeElement === bar ? bar.dataset.start : null;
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

  shown() {
    const start = this.pointed ?? this.focused;
    return start === this.dismissed ? null : start;
  },

  point(start) {
    if (start === this.pointed) return;
    // Once the pointer was elsewhere, the dismissed bar shows its tooltip again.
    if (start !== this.dismissed) this.dismissed = null;
    this.pointed = start;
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
    const start = this.shown();
    const shown = bars.find((bar) => bar.dataset.start === start && !bar.closest("[inert]"));
    const stop = bars.find((bar) => bar.dataset.start === this.focused) || bars.at(-1);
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
