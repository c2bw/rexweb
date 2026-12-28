/**
 * Browser-safe keyboard routing engine and LiveView hook for RexWeb (M9).
 *
 * Single-route contract:
 * - Workspace shortcuts and prefix sequences are intercepted here in capture
 *   phase only when matched; unmatched keys flow directly to the terminal without
 *   ever duplicating input or firing during IME composition or password entry.
 */

export const RESERVED_SHORTCUTS = new Set([
  "Ctrl+W",
  "Ctrl+T",
  "Ctrl+N",
  "Ctrl+R",
  "Ctrl+L",
  "Ctrl+Shift+I",
  "Ctrl+Shift+J",
  "F12",
  "Meta+W",
  "Meta+T",
  "Meta+N",
  "Meta+R",
  "Meta+L",
  "Meta+Q",
]);

export const DEFAULT_PREFIX = "Ctrl+Shift+X";
export const PREFIX_TIMEOUT_MS = 2000;

export const REPEATABLE_ACTIONS = new Set([
  "pane.resize_grow",
  "pane.resize_shrink",
  "pane.focus_next",
  "pane.focus_prev",
  "pane.focus_left",
  "pane.focus_right",
  "pane.focus_up",
  "pane.focus_down",
  "window.next",
  "window.prev",
]);

export const DEFAULT_BINDINGS = [
  { combo: "Ctrl+Shift+P", actionId: "palette.toggle", context: "global", prefix: null },
  { combo: "Meta+Shift+P", actionId: "palette.toggle", context: "global", prefix: null },
  { combo: "Alt+Shift+M", actionId: "workspace.focus_controls", context: "workspace", prefix: null },
  { combo: "Alt+Shift+N", actionId: "session.create", context: "workspace", prefix: null },
  { combo: "Alt+Shift+T", actionId: "window.create", context: "workspace", prefix: null },
  { combo: "Alt+]", actionId: "window.next", context: "workspace", prefix: null },
  { combo: "Alt+[", actionId: "window.prev", context: "workspace", prefix: null },
  { combo: "Alt+Shift+D", actionId: "pane.split_right", context: "terminal", prefix: null },
  { combo: "Alt+Shift+E", actionId: "pane.split_down", context: "terminal", prefix: null },
  { combo: "Alt+.", actionId: "pane.focus_next", context: "workspace", prefix: null },
  { combo: "Alt+,", actionId: "pane.focus_prev", context: "workspace", prefix: null },
  { combo: "Alt+Shift+H", actionId: "pane.focus_left", context: "workspace", prefix: null },
  { combo: "Alt+Shift+L", actionId: "pane.focus_right", context: "workspace", prefix: null },
  { combo: "Alt+Shift+K", actionId: "pane.focus_up", context: "workspace", prefix: null },
  { combo: "Alt+Shift+J", actionId: "pane.focus_down", context: "workspace", prefix: null },
  { combo: "Alt+Shift+Z", actionId: "pane.zoom", context: "terminal", prefix: null },
  { combo: "Alt+Shift+F", actionId: "pane.search", context: "terminal", prefix: null },
  { combo: "Alt+Shift+C", actionId: "pane.copy_mode", context: "terminal", prefix: null },
  { combo: "Ctrl+Shift+U", actionId: "workspace.undo_close", context: "workspace", prefix: null },
  { combo: "Alt+=", actionId: "pane.resize_grow", context: "terminal", prefix: null },
  { combo: "Alt+-", actionId: "pane.resize_shrink", context: "terminal", prefix: null },
  // Prefix sequence bindings (Ctrl+Shift+X -> key)
  { combo: "d", actionId: "pane.split_right", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "e", actionId: "pane.split_down", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "z", actionId: "pane.zoom", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "t", actionId: "window.create", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "n", actionId: "window.next", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "p", actionId: "window.prev", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "f", actionId: "pane.search", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "c", actionId: "pane.copy_mode", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "h", actionId: "pane.focus_left", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "j", actionId: "pane.focus_down", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "k", actionId: "pane.focus_up", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "l", actionId: "pane.focus_right", context: "workspace", prefix: DEFAULT_PREFIX },
  { combo: "u", actionId: "workspace.undo_close", context: "workspace", prefix: DEFAULT_PREFIX },
];

const ALT_CODE_MAP = {
  BracketLeft: "[",
  BracketRight: "]",
  Comma: ",",
  Period: ".",
  Equal: "=",
  Minus: "-",
};

function resolveAltKey(e) {
  const code = e.code;
  if (typeof code !== "string" || code.length === 0) return e.key;
  if (/^Key[A-Z]$/.test(code)) return code.slice(3);
  if (/^Digit[0-9]$/.test(code)) return code.slice(5);
  if (Object.prototype.hasOwnProperty.call(ALT_CODE_MAP, code)) return ALT_CODE_MAP[code];
  return e.key;
}

export function normalizeKeyEvent(e) {
  if (!e || typeof e.key !== "string") return "";
  if (["Control", "Shift", "Alt", "Meta"].includes(e.key)) return "";

  const parts = [];
  if (e.ctrlKey) parts.push("Ctrl");
  if (e.metaKey) parts.push("Meta");
  if (e.altKey) parts.push("Alt");
  if (e.shiftKey && (e.key.length > 1 || e.ctrlKey || e.altKey || e.metaKey)) {
    parts.push("Shift");
  }

  let key = e.altKey ? resolveAltKey(e) : e.key;
  if (key.length === 1) {
    key = parts.length > 0 ? key.toUpperCase() : key;
  }
  parts.push(key);
  return parts.join("+");
}

export function detectConflicts(bindings) {
  const seen = new Map();
  const conflicts = [];
  for (const b of bindings) {
    const k = `${b.prefix || ""}::${b.combo}`;
    if (seen.has(k)) {
      conflicts.push({ key: k, actions: [seen.get(k), b.actionId] });
    } else {
      seen.set(k, b.actionId);
    }
  }
  return conflicts;
}

export function detectContext(target, { paletteOpen = false, copyMode = false } = {}) {
  if (paletteOpen) return "palette";
  if (target) {
    const tag = (target.tagName || "").toUpperCase();
    if (tag === "INPUT" && target.type === "password") return "password";
    if (target.closest && (target.closest(".rex-terminal-host") || target.closest(".xterm"))) {
      return copyMode ? "copy" : "terminal";
    }
    if (tag === "INPUT" || tag === "TEXTAREA" || target.isContentEditable) {
      return "text_input";
    }
  }
  return copyMode ? "copy" : "workspace";
}

export function createKeymapEngine(bindings = DEFAULT_BINDINGS, opts = {}) {
  const prefix = opts.prefix || DEFAULT_PREFIX;
  const prefixTimeoutMs = opts.prefixTimeoutMs ?? PREFIX_TIMEOUT_MS;
  let prefixActive = false;
  let prefixStartedAt = 0;

  const findBinding = (combo, activePrefix) =>
    bindings.find(
      (b) =>
        b.prefix === activePrefix &&
        (activePrefix ? b.combo.toLowerCase() === combo.toLowerCase() : b.combo === combo)
    );

  return {
    isPrefixActive(nowMs = Date.now()) {
      if (prefixActive && nowMs - prefixStartedAt > prefixTimeoutMs) {
        prefixActive = false;
      }
      return prefixActive;
    },

    cancelPrefix() {
      prefixActive = false;
    },

    handleKeyDown(e, context, nowMs = Date.now()) {
      // Never intercept IME composition or password fields
      if (!e || e.isComposing || e.keyCode === 229) return { handled: false };
      if (context === "password" || context === "palette" || context === "copy") {
        return { handled: false };
      }

      const combo = normalizeKeyEvent(e);
      if (!combo) return { handled: false };

      if (prefixActive && nowMs - prefixStartedAt > prefixTimeoutMs) {
        prefixActive = false;
      }

      // Inside normal text inputs, only allow global palette toggle
      if (context === "text_input") {
        const globalMatch = findBinding(combo, null);
        if (globalMatch && globalMatch.context === "global") {
          return { handled: true, actionId: globalMatch.actionId };
        }
        return { handled: false };
      }

      if (prefixActive) {
        prefixActive = false;
        if (combo === "Escape") {
          return { handled: true, mode: "normal" };
        }
        const seqMatch = findBinding(combo, prefix);
        if (seqMatch) {
          return { handled: true, actionId: seqMatch.actionId, mode: "normal" };
        }
        return { handled: true, mode: "normal", unmatchedPrefix: true };
      }

      if (combo === prefix) {
        if (e.repeat) return { handled: true, mode: "prefix" };
        prefixActive = true;
        prefixStartedAt = nowMs;
        return { handled: true, mode: "prefix" };
      }

      if (RESERVED_SHORTCUTS.has(combo)) {
        return { handled: false };
      }

      const match = findBinding(combo, null);
      if (!match) return { handled: false };

      if (e.repeat && !REPEATABLE_ACTIONS.has(match.actionId)) {
        return { handled: true, suppressedRepeat: true };
      }

      return { handled: true, actionId: match.actionId };
    },
  };
}

const OVERRIDES_KEY = "rexweb:keymap_overrides";

export function normalizeComboString(combo) {
  if (typeof combo !== "string") return "";
  const parts = combo
    .trim()
    .split("+")
    .map((p) => p.trim())
    .filter(Boolean);
  if (parts.length === 0) return "";
  const keyRaw = parts.pop();
  const modSet = new Set();
  for (const mod of parts) {
    const lower = mod.toLowerCase();
    if (lower === "ctrl" || lower === "control") modSet.add("Ctrl");
    else if (lower === "alt" || lower === "option") modSet.add("Alt");
    else if (lower === "shift") modSet.add("Shift");
    else if (lower === "meta" || lower === "cmd" || lower === "super") modSet.add("Meta");
    else return combo.trim();
  }
  const orderedMods = ["Ctrl", "Alt", "Shift", "Meta"].filter((m) => modSet.has(m));
  let key = keyRaw;
  if (/^f([1-9]|1[0-9]|2[0-4])$/i.test(key)) {
    key = key.toUpperCase();
  } else if (key.length === 1 && orderedMods.length > 0 && /[a-z]/i.test(key)) {
    key = key.toUpperCase();
  }
  return orderedMods.length > 0 ? `${orderedMods.join("+")}+${key}` : key;
}

export function mergeBindingsWithOverrides(defaults, overrides = {}) {
  if (!overrides || typeof overrides !== "object") return defaults;
  const result = defaults.map((b) => ({ ...b }));
  const appliedOverrides = [];

  for (const [actionId, combo] of Object.entries(overrides)) {
    if (typeof actionId !== "string" || typeof combo !== "string") continue;
    const normalized = normalizeComboString(combo);
    if (!normalized || RESERVED_SHORTCUTS.has(normalized) || normalized === DEFAULT_PREFIX) continue;
    appliedOverrides.push({ actionId, combo: normalized });
  }

  for (const { actionId, combo } of appliedOverrides) {
    // Remove default non-prefix entries for the overridden action and any conflicting combo
    for (let i = result.length - 1; i >= 0; i--) {
      if (result[i].prefix === null && result[i].actionId === actionId) {
        result.splice(i, 1);
      } else if (result[i].prefix === null && result[i].combo === combo) {
        result.splice(i, 1);
      }
    }
    const base = defaults.find((b) => b.actionId === actionId && b.prefix === null);
    result.unshift({
      combo,
      actionId,
      context: base?.context || "workspace",
      prefix: null,
    });
  }
  return result;
}

function readStoredOverrides() {
  try {
    const raw = localStorage.getItem(OVERRIDES_KEY);
    const parsed = raw ? JSON.parse(raw) : {};
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

export const KeymapHook = {
  mounted() {
    const storedOverrides = readStoredOverrides();
    this.engine = createKeymapEngine(mergeBindingsWithOverrides(DEFAULT_BINDINGS, storedOverrides));
    this.prefixTimer = null;
    this.overlay = null;
    this.returnFocus = null;
    this.dismissedEscape = false;

    if (typeof this.pushEvent === "function" && Object.keys(storedOverrides).length > 0) {
      this.pushEvent("hydrate_keymap_overrides", { overrides: storedOverrides });
    }

    if (typeof this.handleEvent === "function") {
      this.handleEvent("keymap:overrides", ({ overrides }) => {
        const next = overrides && typeof overrides === "object" ? overrides : {};
        try {
          if (Object.keys(next).length === 0) localStorage.removeItem(OVERRIDES_KEY);
          else localStorage.setItem(OVERRIDES_KEY, JSON.stringify(next));
        } catch {
          // Storage disabled; overrides still apply for this session.
        }
        this.engine = createKeymapEngine(mergeBindingsWithOverrides(DEFAULT_BINDINGS, next));
      });
      this.handleEvent("workspace:focus_control", ({ id }) => {
        const target = document.getElementById(id);
        const overlay = this.currentOverlay();
        if (this.el.contains(target) && (!overlay || overlay.contains(target))) this.focusControl(target);
      });
    }

    this.setPrefixIndicator = (active) => {
      const badge = document.querySelector("[data-keymap-prefix-badge]");
      if (badge) badge.hidden = !active;
    };

    this.onKeyDown = (e) => {
      if (e.defaultPrevented || e.isComposing || e.keyCode === 229) return;

      const overlay = this.currentOverlay();
      if (normalizeKeyEvent(e) === "Escape") {
        if (!e.repeat) this.dismissedEscape = false;
        const scope = e.target.closest?.("[data-escape-scope]");
        const inlineDismiss = scope && (!overlay || overlay.contains(scope))
          ? scope.querySelector("[data-escape-dismiss]")
          : null;

        if (overlay || inlineDismiss || this.dismissedEscape) {
          e.preventDefault();
          e.stopImmediatePropagation();
          this.dismissedEscape = true;
          if (!e.repeat) {
            if (inlineDismiss) inlineDismiss.click();
            else if (overlay) this.pushEvent(overlay.dataset.dismissEvent, {});
          }
          return;
        }
      }

      if (overlay) {
        if (e.key === "Tab" && !e.ctrlKey && !e.metaKey && !e.altKey) {
          this.wrapOverlayFocus(e, overlay);
        }
        return;
      }

      const copyMode = Boolean(e.target.closest?.('[data-copy-mode="true"]'));
      const context = detectContext(e.target, { copyMode });
      const result = this.engine.handleKeyDown(e, context, Date.now());
      if (!result.handled) return;

      e.preventDefault();
      e.stopPropagation();

      if (result.mode === "prefix") {
        this.setPrefixIndicator(true);
        clearTimeout(this.prefixTimer);
        this.prefixTimer = setTimeout(() => {
          this.engine.cancelPrefix();
          this.setPrefixIndicator(false);
        }, PREFIX_TIMEOUT_MS);
        return;
      }

      if (result.mode === "normal") {
        clearTimeout(this.prefixTimer);
        this.setPrefixIndicator(false);
      }

      if (result.actionId === "palette.toggle") {
        this.pushEvent("palette_toggle", {});
      } else if (result.actionId) {
        this.pushEvent("dispatch_action", { action_id: result.actionId });
      }
    };

    this.onFocusIn = (e) => {
      const overlay = this.currentOverlay();
      if (overlay && !overlay.contains(e.target)) this.focusOverlay(overlay);
    };
    this.onKeyUp = (e) => {
      if (e.key === "Escape" && this.dismissedEscape) {
        this.dismissedEscape = false;
        e.preventDefault();
        e.stopImmediatePropagation();
      }
    };
    this.onBackdropClick = (e) => {
      const overlay = this.currentOverlay();
      if (overlay && e.target === overlay && overlay.dataset.dismissEvent) {
        this.pushEvent(overlay.dataset.dismissEvent, {});
      }
    };
    this.onResize = () => this.syncOverlay();
    window.addEventListener("keydown", this.onKeyDown, true);
    window.addEventListener("keyup", this.onKeyUp, true);
    this.el.addEventListener("focusin", this.onFocusIn);
    this.el.addEventListener("click", this.onBackdropClick);
    window.addEventListener("resize", this.onResize);
    this.syncOverlay();
  },

  destroyed() {
    clearTimeout(this.prefixTimer);
    if (this.onKeyDown) window.removeEventListener("keydown", this.onKeyDown, true);
    window.removeEventListener("keyup", this.onKeyUp, true);
    this.el.removeEventListener("focusin", this.onFocusIn);
    this.el.removeEventListener("click", this.onBackdropClick);
    window.removeEventListener("resize", this.onResize);
  },

  currentOverlay() {
    const overlay = document.getElementById(this.el.dataset.overlay || "");
    if (!overlay || !overlay.getClientRects().length) return null;
    if (overlay.hasAttribute("data-mobile-overlay") && getComputedStyle(overlay).position !== "fixed") return null;
    return overlay;
  },

  syncOverlay(previousFocus = document.activeElement) {
    const overlay = this.currentOverlay();
    if (overlay !== this.overlay) {
      if (overlay && !this.overlay) {
        this.returnFocus = previousFocus;
        this.engine.cancelPrefix();
        clearTimeout(this.prefixTimer);
        this.setPrefixIndicator(false);
      } else if (!overlay) {
        this.focusControl(this.returnFocus);
        this.returnFocus = null;
      }
      this.overlay = overlay;
      if (overlay) this.focusOverlay(overlay);
    } else if (overlay && !overlay.contains(document.activeElement)) {
      const replacement = previousFocus?.id && document.getElementById(previousFocus.id);
      if (replacement && overlay.contains(replacement) &&
          replacement.getClientRects().length && !replacement.matches(":disabled")) {
        this.focusControl(replacement);
      } else {
        this.focusOverlay(overlay);
      }
    }
  },

  focusControl(target) {
    if (target && this.el.contains(target) && target.getClientRects().length && !target.matches(":disabled")) {
      target.focus({ preventScroll: true });
    } else {
      const terminal = this.el.querySelector('.rex-terminal-host[data-focused="true"]');
      (terminal || this.el.querySelector("#workspace-palette-button"))?.focus({ preventScroll: true });
    }
  },

  focusOverlay(overlay) {
    (overlay.querySelector("[data-overlay-focus]") || overlay).focus({ preventScroll: true });
  },

  wrapOverlayFocus(event, overlay) {
    const controls = Array.from(overlay.querySelectorAll("a[href], button, input, select, textarea, [tabindex]"))
      .filter((element) => element.tabIndex >= 0 && !element.matches(":disabled") && element.getClientRects().length)
      // A radio group is one tab stop.
      .filter((element) => element.type !== "radio" || element.checked);
    const active = document.activeElement;
    if (!controls.length || !controls.includes(active) ||
        active === (event.shiftKey ? controls[0] : controls.at(-1))) {
      event.preventDefault();
      (event.shiftKey ? controls.at(-1) : controls[0])?.focus();
    }
  },
};
