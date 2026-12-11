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
        const seq = SPECIAL_SEQUENCES[key];
        this.reset();
        return seq;
      }

      if (typeof key !== "string" || key.length !== 1) return "";
      let out = key;
      if (ctrlLatched) {
        const code = key.toUpperCase().charCodeAt(0);
        if (code >= 64 && code <= 95) {
          out = String.fromCharCode(code - 64);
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

export const MobileToolbarHook = {
  mounted() {
    this.engine = createMobileToolbarEngine();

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
        if (text && navigator.clipboard?.writeText) {
          navigator.clipboard.writeText(text).then(() => {
            const orig = copyBtn.textContent;
            copyBtn.textContent = "Copied";
            setTimeout(() => {
              copyBtn.textContent = orig;
            }, 900);
          }).catch(() => {});
        }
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
      } else {
        ws.style.height = "";
      }
    };

    this.el.addEventListener("click", this.onClick);
    window.addEventListener("blur", this.onBlur);
    if (window.visualViewport) {
      window.visualViewport.addEventListener("resize", this.syncViewportHeight);
      window.addEventListener("resize", this.syncViewportHeight);
      this.syncViewportHeight();
    }
  },

  destroyed() {
    if (this.onClick) this.el.removeEventListener("click", this.onClick);
    if (this.onBlur) window.removeEventListener("blur", this.onBlur);
    if (window.visualViewport && this.syncViewportHeight) {
      window.visualViewport.removeEventListener("resize", this.syncViewportHeight);
      window.removeEventListener("resize", this.syncViewportHeight);
    }
  },
};
