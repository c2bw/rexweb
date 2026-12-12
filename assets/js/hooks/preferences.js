/**
 * Browser-local terminal appearance controls.
 */
const THEME_LABELS = {
  dark: "Dark",
  light: "Light",
  "high-contrast": "High Contrast",
  nordic: "Nordic Slate",
  custom: "Custom",
};

export const PreferencesHook = {
  mounted() {
    this.syncButtons();
    this.onPrefsChanged = () => this.syncButtons();
    window.addEventListener("rexweb:prefs-changed", this.onPrefsChanged);

    this.el.addEventListener("click", (e) => {
      const btn = e.target.closest("[data-pref-action]");
      if (!btn) return;
      this.applyAction(btn.dataset.prefAction);
    });

    this.handleEvent("prefs:action", ({ action }) => {
      this.applyAction(action);
    });
  },

  destroyed() {
    window.removeEventListener("rexweb:prefs-changed", this.onPrefsChanged);
  },

  applyAction(action) {
    if (action === "toggle-theme") {
      const next = this.getTheme() === "light" ? "dark" : "light";
      try {
        localStorage.setItem("rexweb:theme", next);
      } catch {
        // ignore
      }
      window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
    } else if (action === "font-inc" || action === "font-dec") {
      const delta = action === "font-inc" ? 1 : -1;
      const next = Math.max(11, Math.min(22, this.getFontSize() + delta));
      try {
        localStorage.setItem("rexweb:font_size", String(next));
      } catch {
        // ignore
      }
      window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
    }
  },

  getTheme() {
    try {
      return localStorage.getItem("rexweb:theme") || "dark";
    } catch {
      return "dark";
    }
  },

  getFontSize() {
    try {
      const n = parseInt(localStorage.getItem("rexweb:font_size") || "14", 10);
      return Number.isFinite(n) ? Math.max(11, Math.min(22, n)) : 14;
    } catch {
      return 14;
    }
  },

  syncButtons() {
    const theme = this.getTheme();
    const size = this.getFontSize();
    const themeLabel = this.el.querySelector("[data-pref-theme-label]");
    if (themeLabel) themeLabel.textContent = Object.hasOwn(THEME_LABELS, theme) ? THEME_LABELS[theme] : "Dark";
    const sizeLabel = this.el.querySelector("[data-pref-size-label]");
    if (sizeLabel) sizeLabel.textContent = `${size}px`;
  },
};

export const AppearanceControlsHook = {
  mounted() {
    this.syncInputs();

    this.el.addEventListener("change", (e) => {
      const sel = e.target.closest("[data-pref-select]");
      if (sel) {
        const key = sel.dataset.prefSelect;
        try {
          localStorage.setItem(`rexweb:${key}`, sel.value);
        } catch {
          // ignore
        }
        window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
        return;
      }

      const chk = e.target.closest("[data-pref-checkbox]");
      if (chk) {
        const key = chk.dataset.prefCheckbox;
        try {
          localStorage.setItem(`rexweb:${key}`, String(chk.checked));
        } catch {
          // ignore
        }
        window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
      }
    });

    this.el.addEventListener("click", (e) => {
      if (e.target.closest("[data-pref-reset]")) {
        try {
          ["theme", "font_size", "font_family", "cursor_style", "cursor_blink", "custom_theme"].forEach(
            (k) => localStorage.removeItem(`rexweb:${k}`)
          );
        } catch {
          // ignore
        }
        this.syncInputs();
        window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
      }
    });

    this.handleEvent("prefs:custom_theme", (theme) => {
      try {
        localStorage.setItem("rexweb:custom_theme", JSON.stringify(theme));
        localStorage.setItem("rexweb:theme", "custom");
      } catch {
        // ignore
      }
      this.syncInputs();
      window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
    });
  },

  syncInputs() {
    const read = (k, def) => {
      try {
        return localStorage.getItem(`rexweb:${k}`) || def;
      } catch {
        return def;
      }
    };
    const themeSel = this.el.querySelector('[data-pref-select="theme"]');
    if (themeSel) themeSel.value = read("theme", "dark");
    const fontSel = this.el.querySelector('[data-pref-select="font_family"]');
    if (fontSel) fontSel.value = read("font_family", "monospace");
    const cursorSel = this.el.querySelector('[data-pref-select="cursor_style"]');
    if (cursorSel) cursorSel.value = read("cursor_style", "block");
    const blinkChk = this.el.querySelector('[data-pref-checkbox="cursor_blink"]');
    if (blinkChk) blinkChk.checked = read("cursor_blink", "true") !== "false";
  },
};
