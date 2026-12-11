/**
 * Accessible keyboard & focus-trap hook for the RexWeb Command Palette (M8).
 *
 * - Focuses the palette search/parameter input on open.
 * - Traps Tab/Shift+Tab inside the active modal dialog.
 * - Routes ArrowUp/ArrowDown/Escape directly to LiveView palette events.
 * - Clicks on the dimmed backdrop close the palette.
 */
export const CommandPaletteHook = {
  mounted() {
    this.focusInitial();

    this.onKeyDown = (e) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        this.pushEvent("palette_close", {});
        return;
      }

      if (e.key === "ArrowDown" || e.key === "ArrowUp") {
        const input = this.el.querySelector("#command-palette-input");
        if (input) {
          e.preventDefault();
          e.stopPropagation();
          this.pushEvent("palette_move", { delta: e.key === "ArrowDown" ? 1 : -1 });
          return;
        }
      }

      if (e.key === "Tab") {
        this.trapFocus(e);
      }
    };

    this.onClickBackdrop = (e) => {
      if (e.target === this.el) {
        this.pushEvent("palette_close", {});
      }
    };

    window.addEventListener("keydown", this.onKeyDown, true);
    this.el.addEventListener("click", this.onClickBackdrop);
  },

  updated() {
    const selected = this.el.querySelector('[data-selected="true"]');
    if (selected && typeof selected.scrollIntoView === "function") {
      selected.scrollIntoView({ block: "nearest" });
    }
    if (!this.el.contains(document.activeElement)) {
      this.focusInitial();
    } else {
      const paramInput = this.el.querySelector("#palette-param-input");
      if (paramInput && document.activeElement !== paramInput) {
        paramInput.focus();
      }
    }
  },

  destroyed() {
    if (this.onKeyDown) window.removeEventListener("keydown", this.onKeyDown, true);
    if (this.onClickBackdrop) this.el.removeEventListener("click", this.onClickBackdrop);
  },

  focusInitial() {
    const target =
      this.el.querySelector("#command-palette-input") ||
      this.el.querySelector("#palette-param-input") ||
      this.el.querySelector('[data-testid="confirm-accept-btn"]');
    if (target) target.focus();
  },

  trapFocus(e) {
    const focusables = Array.from(
      this.el.querySelectorAll(
        'button:not([disabled]), input:not([disabled]), [tabindex]:not([tabindex="-1"])'
      )
    );
    if (focusables.length === 0) return;
    const first = focusables[0];
    const last = focusables[focusables.length - 1];
    if (e.shiftKey && document.activeElement === first) {
      e.preventDefault();
      last.focus();
    } else if (!e.shiftKey && document.activeElement === last) {
      e.preventDefault();
      first.focus();
    }
  },
};
