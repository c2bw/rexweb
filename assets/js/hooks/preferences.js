/**
 * Browser-local terminal appearance and activity sound controls.
 */
import {
  SOUND_PREF_KEYS,
  readSoundPrefs,
  playSoundPreview,
  unlockAudioContext,
} from "./activity_sound";

const THEME_LABELS = {
  dark: "Dark",
  light: "Light",
  "high-contrast": "High Contrast",
  nordic: "Nordic Slate",
  custom: "Custom",
};

const CHROME_THEME_COLORS = {
  dark: "#0f1316",
  light: "#f3f6f5",
  nordic: "#1f2430",
  "high-contrast": "#000000",
  custom: "#0f1316",
};

export function applyChromeTheme(themeName) {
  let theme = themeName;
  if (!theme) {
    try {
      theme = localStorage.getItem("rexweb:theme") || "dark";
    } catch {
      theme = "dark";
    }
  }
  const normalized = Object.hasOwn(THEME_LABELS, theme) ? theme : "dark";
  if (typeof document !== "undefined") {
    document.documentElement.dataset.rexTheme = normalized;
    const meta = document.querySelector('meta[name="theme-color"]');
    if (meta && Object.hasOwn(CHROME_THEME_COLORS, normalized)) {
      meta.setAttribute("content", CHROME_THEME_COLORS[normalized]);
    }
  }
  return normalized;
}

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
    } else if (action === "toggle-sound") {
      const nextEnabled = !this.getSoundEnabled();
      try {
        localStorage.setItem("rexweb:sound_enabled", String(nextEnabled));
      } catch {
        // ignore
      }
      if (nextEnabled) {
        unlockAudioContext();
        playSoundPreview("done");
      }
      window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
    }
  },

  getSoundEnabled() {
    return readSoundPrefs().sound_enabled;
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
    const soundEnabled = this.getSoundEnabled();
    applyChromeTheme(theme);
    const themeLabel = this.el.querySelector("[data-pref-theme-label]");
    if (themeLabel) themeLabel.textContent = Object.hasOwn(THEME_LABELS, theme) ? THEME_LABELS[theme] : "Dark";
    const sizeLabel = this.el.querySelector("[data-pref-size-label]");
    if (sizeLabel) sizeLabel.textContent = `${size}px`;
    const soundLabel = this.el.querySelector("[data-pref-sound-label]");
    if (soundLabel) soundLabel.textContent = soundEnabled ? "Sound On" : "Sound Off";
    const soundBtn = this.el.querySelector('[data-pref-action="toggle-sound"]');
    if (soundBtn) soundBtn.setAttribute("aria-pressed", String(soundEnabled));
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
        if (key === "sound_enabled" && chk.checked) {
          unlockAudioContext();
        }
        window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
        return;
      }

      const range = e.target.closest("[data-pref-range]");
      if (range) {
        const key = range.dataset.prefRange;
        try {
          localStorage.setItem(`rexweb:${key}`, String(range.value));
        } catch {
          // ignore
        }
        window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
      }
    });

    this.el.addEventListener("input", (e) => {
      const range = e.target.closest("[data-pref-range]");
      if (!range) return;
      const key = range.dataset.prefRange;
      try {
        localStorage.setItem(`rexweb:${key}`, String(range.value));
      } catch {
        // ignore
      }
      if (key === "sound_volume") {
        const label = this.el.querySelector("[data-pref-volume-label]");
        if (label) label.textContent = `${range.value}%`;
      }
    });

    this.el.addEventListener("click", (e) => {
      const testBtn = e.target.closest("[data-sound-test]");
      if (testBtn) {
        const cue = testBtn.dataset.soundTest;
        if (cue === "done" || cue === "attention") {
          playSoundPreview(cue);
        }
        return;
      }

      if (e.target.closest("[data-pref-reset]")) {
        try {
          [
            "theme",
            "font_size",
            "font_family",
            "cursor_style",
            "cursor_blink",
            "custom_theme",
            ...SOUND_PREF_KEYS,
          ].forEach((k) => localStorage.removeItem(`rexweb:${k}`));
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

    this.onPrefsChanged = () => this.syncInputs();
    window.addEventListener("rexweb:prefs-changed", this.onPrefsChanged);
  },

  destroyed() {
    if (this.onPrefsChanged) {
      window.removeEventListener("rexweb:prefs-changed", this.onPrefsChanged);
    }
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
    const theme = read("theme", "dark");
    if (themeSel) themeSel.value = theme;
    applyChromeTheme(theme);
    const fontSel = this.el.querySelector('[data-pref-select="font_family"]');
    if (fontSel) fontSel.value = read("font_family", "monospace");
    const cursorSel = this.el.querySelector('[data-pref-select="cursor_style"]');
    if (cursorSel) cursorSel.value = read("cursor_style", "block");
    const blinkChk = this.el.querySelector('[data-pref-checkbox="cursor_blink"]');
    if (blinkChk) blinkChk.checked = read("cursor_blink", "true") !== "false";

    const sound = readSoundPrefs();
    const soundEnabledChk = this.el.querySelector('[data-pref-checkbox="sound_enabled"]');
    if (soundEnabledChk) soundEnabledChk.checked = sound.sound_enabled;
    const soundDoneChk = this.el.querySelector('[data-pref-checkbox="sound_on_done"]');
    if (soundDoneChk) soundDoneChk.checked = sound.sound_on_done;
    const soundAttentionChk = this.el.querySelector('[data-pref-checkbox="sound_on_attention"]');
    if (soundAttentionChk) soundAttentionChk.checked = sound.sound_on_attention;
    const soundScopeSel = this.el.querySelector('[data-pref-select="sound_scope"]');
    if (soundScopeSel) soundScopeSel.value = sound.sound_scope;
    const soundPresetSel = this.el.querySelector('[data-pref-select="sound_preset"]');
    if (soundPresetSel) soundPresetSel.value = sound.sound_preset;
    const soundVolRange = this.el.querySelector('[data-pref-range="sound_volume"]');
    if (soundVolRange) soundVolRange.value = String(sound.sound_volume);
    const soundVolLabel = this.el.querySelector("[data-pref-volume-label]");
    if (soundVolLabel) soundVolLabel.textContent = `${sound.sound_volume}%`;
    const soundOptions = this.el.querySelector("[data-sound-options]");
    if (soundOptions) soundOptions.classList.toggle("opacity-60", !sound.sound_enabled);
  },
};
