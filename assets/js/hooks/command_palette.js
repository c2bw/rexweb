/** Keyboard navigation for the palette's search results. */
export const CommandPaletteHook = {
  mounted() {
    this.onKeyDown = (event) => {
      if (event.isComposing || event.keyCode === 229 || event.target.id !== "command-palette-input") return;
      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        event.preventDefault();
        event.stopPropagation();
        this.pushEvent("palette_move", { delta: event.key === "ArrowDown" ? 1 : -1 });
      }
    };

    this.onClickBackdrop = (event) => {
      if (event.target === this.el) this.pushEvent("palette_close", {});
    };

    this.el.addEventListener("keydown", this.onKeyDown);
    this.el.addEventListener("click", this.onClickBackdrop);
    this.handleEvent("palette:reveal", () => {
      this.el.querySelector('[data-selected="true"]')?.scrollIntoView({ block: "nearest" });
    });
  },

  destroyed() {
    this.el.removeEventListener("keydown", this.onKeyDown);
    this.el.removeEventListener("click", this.onClickBackdrop);
  },
};
