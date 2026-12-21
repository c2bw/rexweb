/**
 * Mobile / touch modifier toolbar engine for RexWeb (M20).
 *
 * - Provides Esc, Tab, Ctrl (latch), Alt (latch), Arrow keys, Home/End,
 *   PageUp/PageDown, and Ctrl+C interrupt without mutating Rex server layout.
 * - Resets latched modifiers on blur or reconnect so modifiers never stick.
 */

const SPECIAL_SEQUENCES = {
  Esc: "\x1b",
  Tab: "\t",
  ArrowUp: "\x1b[A",
  ArrowDown: "\x1b[B",
  ArrowRight: "\x1b[C",
  ArrowLeft: "\x1b[D",
  Home: "\x1b[H",
  End: "\x1b[F",
  PageUp: "\x1b[5~",
  PageDown: "\x1b[6~",
  Interrupt: "\x03",
};

const CSI_FINAL = {
  ArrowUp: "A",
  ArrowDown: "B",
  ArrowRight: "C",
  ArrowLeft: "D",
  Home: "H",
  End: "F",
};

const CSI_TILDE = {
  PageUp: "5",
  PageDown: "6",
};

const MIN_FONT_SIZE = 11;
const MAX_FONT_SIZE = 22;

export function createMobileToolbarEngine() {
  let ctrlLatched = false;
  let altLatched = false;

  return {
    state() {
      return { ctrl: ctrlLatched, alt: altLatched };
    },

    reset() {
      ctrlLatched = false;
      altLatched = false;
    },

    toggleModifier(mod) {
      if (mod === "Ctrl") ctrlLatched = !ctrlLatched;
      if (mod === "Alt") altLatched = !altLatched;
      return this.state();
    },

    encodeKey(key) {
      if (Object.prototype.hasOwnProperty.call(SPECIAL_SEQUENCES, key)) {
        const modParam = 1 + (altLatched ? 2 : 0) + (ctrlLatched ? 4 : 0);
        let seq = SPECIAL_SEQUENCES[key];
        if (modParam > 1) {
          if (Object.prototype.hasOwnProperty.call(CSI_FINAL, key)) {
            seq = `\x1b[1;${modParam}${CSI_FINAL[key]}`;
          } else if (Object.prototype.hasOwnProperty.call(CSI_TILDE, key)) {
            seq = `\x1b[${CSI_TILDE[key]};${modParam}~`;
          } else if (altLatched && (key === "Esc" || key === "Tab")) {
            seq = `\x1b${seq}`;
          }
        }
        this.reset();
        return seq;
      }

      if (typeof key !== "string" || key.length !== 1) return "";
      let out = key;
      if (ctrlLatched) {
        if (key === " ") {
          out = "\x00";
        } else {
          const code = key.toUpperCase().charCodeAt(0);
          if (code >= 64 && code <= 95) {
            out = String.fromCharCode(code - 64);
          }
        }
      }
      if (altLatched) {
        out = `\x1b${out}`;
      }
      this.reset();
      return out;
    },
  };
}

async function copyTextFallback(text) {
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      return true;
    }
  } catch {
    // Fallback for plain HTTP LAN origins
  }
  let written = false;
  const onCopy = (event) => {
    if (!event.clipboardData) return;
    event.clipboardData.setData("text/plain", text);
    event.preventDefault();
    event.stopPropagation();
    written = true;
  };
  document.addEventListener("copy", onCopy, true);
  try {
    return document.execCommand("copy") && written;
  } catch {
    return false;
  } finally {
    document.removeEventListener("copy", onCopy, true);
  }
}

export const MobileToolbarHook = {
  mounted() {
    this.engine = createMobileToolbarEngine();
    this.copyTimer = null;
    this.disposed = false;

    this.syncModButtons = () => {
      const st = this.engine.state();
      const ctrlBtn = this.el.querySelector('[data-mobile-mod="Ctrl"]');
      const altBtn = this.el.querySelector('[data-mobile-mod="Alt"]');
      if (ctrlBtn) {
        ctrlBtn.setAttribute("aria-pressed", String(st.ctrl));
        ctrlBtn.classList.toggle("bg-emerald-700", st.ctrl);
      }
      if (altBtn) {
        altBtn.setAttribute("aria-pressed", String(st.alt));
        altBtn.classList.toggle("bg-emerald-700", st.alt);
      }
    };

    this.applyModifiersFn = (data) => {
      const st = this.engine.state();
      if (!st.ctrl && !st.alt) return data;
      if (typeof data === "string" && data.length === 1) {
        const encoded = this.engine.encodeKey(data);
        this.syncModButtons();
        return encoded || data;
      }
      return data;
    };
    window.__rexwebApplyMobileModifiers = this.applyModifiersFn;

    // Keep terminal textarea focused and mobile soft keyboard open when tapping toolbar keys
    this.onPointerDown = (e) => {
      if (e.target.closest("[data-mobile-key], [data-mobile-mod], [data-mobile-copy], [data-mobile-font]")) {
        e.preventDefault();
      }
    };

    this.onClick = (e) => {
      const modBtn = e.target.closest("[data-mobile-mod]");
      if (modBtn) {
        e.preventDefault();
        this.engine.toggleModifier(modBtn.dataset.mobileMod);
        this.syncModButtons();
        return;
      }

      const copyBtn = e.target.closest("[data-mobile-copy]");
      if (copyBtn) {
        e.preventDefault();
        const text = window.__rexwebTerminal?.getSelection?.() || "";
        if (text) {
          copyTextFallback(text).then((ok) => {
            if (!ok || this.disposed) return;
            if (!copyBtn.dataset.origLabel) {
              copyBtn.dataset.origLabel = copyBtn.textContent;
            }
            copyBtn.textContent = "Copied";
            clearTimeout(this.copyTimer);
            this.copyTimer = setTimeout(() => {
              if (!this.disposed) copyBtn.textContent = copyBtn.dataset.origLabel || "Copy";
            }, 900);
          });
        }
        return;
      }

      const fontBtn = e.target.closest("[data-mobile-font]");
      if (fontBtn) {
        e.preventDefault();
        const delta = Number(fontBtn.dataset.mobileFont) || 0;
        let current = 14;
        try {
          const parsed = Number(localStorage.getItem("rexweb:font_size"));
          if (Number.isFinite(parsed) && parsed >= MIN_FONT_SIZE && parsed <= MAX_FONT_SIZE) {
            current = parsed;
          }
          const next = Math.max(MIN_FONT_SIZE, Math.min(MAX_FONT_SIZE, current + delta));
          localStorage.setItem("rexweb:font_size", String(next));
        } catch {
          // ignore
        }
        window.dispatchEvent(new CustomEvent("rexweb:prefs-changed"));
        return;
      }

      const keyBtn = e.target.closest("[data-mobile-key]");
      if (keyBtn) {
        e.preventDefault();
        const seq = this.engine.encodeKey(keyBtn.dataset.mobileKey);
        this.syncModButtons();
        if (seq && typeof window.__rexwebSendActiveInput === "function") {
          window.__rexwebSendActiveInput(seq);
        }
      }
    };

    this.onBlur = () => {
      this.engine.reset();
      this.syncModButtons();
    };

    // Keep workspace height synced above mobile soft keyboards
    this.syncViewportHeight = () => {
      const ws = document.getElementById("rexweb-workspace");
      if (!ws || !window.visualViewport) return;
      if (window.innerWidth < 1024) {
        ws.style.height = `${Math.round(window.visualViewport.height)}px`;
        if (window.visualViewport.offsetTop > 0) {
          window.scrollTo(0, 0);
        }
      } else {
        ws.style.height = "";
      }
    };

    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("mousedown", this.onPointerDown);
    this.el.addEventListener("click", this.onClick);
    window.addEventListener("blur", this.onBlur);
    if (window.visualViewport) {
      window.visualViewport.addEventListener("resize", this.syncViewportHeight);
      window.visualViewport.addEventListener("scroll", this.syncViewportHeight);
      window.addEventListener("resize", this.syncViewportHeight);
      this.syncViewportHeight();
    }
  },

  disconnected() {
    this.engine?.reset();
    this.syncModButtons?.();
  },

  reconnected() {
    this.engine?.reset();
    this.syncModButtons?.();
  },

  destroyed() {
    this.disposed = true;
    clearTimeout(this.copyTimer);
    if (window.__rexwebApplyMobileModifiers === this.applyModifiersFn) {
      delete window.__rexwebApplyMobileModifiers;
    }
    if (this.onPointerDown) {
      this.el.removeEventListener("pointerdown", this.onPointerDown);
      this.el.removeEventListener("mousedown", this.onPointerDown);
    }
    if (this.onClick) this.el.removeEventListener("click", this.onClick);
    if (this.onBlur) window.removeEventListener("blur", this.onBlur);
    if (window.visualViewport && this.syncViewportHeight) {
      window.visualViewport.removeEventListener("resize", this.syncViewportHeight);
      window.visualViewport.removeEventListener("scroll", this.syncViewportHeight);
      window.removeEventListener("resize", this.syncViewportHeight);
    }
    const ws = document.getElementById("rexweb-workspace");
    if (ws) ws.style.height = "";
  },
};
