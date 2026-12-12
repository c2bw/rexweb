/**
 * Drag-to-resize split pane divider hook.
 * Previews split ratio smoothly in CSS during pointer drag, then commits the
 * verified normalized ratio (0.1..0.9) to LiveView -> Rex `Blocks.resize/5`
 * on pointer release.
 */
export const SplitPaneHook = {
  mounted() {
    this.dragging = false;

    this.onPointerDown = (e) => {
      e.preventDefault();
      this.dragging = true;
      this.currentRatio = null;
      this.el.setPointerCapture(e.pointerId);
      document.body.style.userSelect = "none";
    };

    this.onPointerMove = (e) => {
      if (!this.dragging) return;
      const container = this.el.parentElement;
      if (!container) return;

      const rect = container.getBoundingClientRect();
      const direction = this.el.dataset.direction;
      let ratio =
        direction === "vertical"
          ? (e.clientY - rect.top) / Math.max(rect.height, 1)
          : (e.clientX - rect.left) / Math.max(rect.width, 1);

      ratio = Math.max(0.1, Math.min(0.9, ratio));
      this.currentRatio = Math.round(ratio * 1000) / 1000;

      const beforeEl = this.el.previousElementSibling;
      const afterEl = this.el.nextElementSibling;
      if (beforeEl && afterEl) {
        beforeEl.style.flex = `${this.currentRatio} 1 0%`;
        afterEl.style.flex = `${1 - this.currentRatio} 1 0%`;
      }
    };

    this.onPointerUp = (e) => {
      if (!this.dragging) return;
      this.dragging = false;
      try {
        this.el.releasePointerCapture(e.pointerId);
      } catch {
        // ignore
      }
      document.body.style.userSelect = "";

      if (typeof this.currentRatio === "number") {
        this.pushEvent("resize_split", {
          first_block_id: this.el.dataset.firstBlockId,
          second_block_id: this.el.dataset.secondBlockId,
          direction: this.el.dataset.direction,
          ratio: this.currentRatio,
        });
      }
    };

    this.onKeyDown = (e) => {
      const direction = this.el.dataset.direction;
      const delta =
        direction === "vertical"
          ? e.key === "ArrowDown" ? 0.05 : e.key === "ArrowUp" ? -0.05 : 0
          : e.key === "ArrowRight" ? 0.05 : e.key === "ArrowLeft" ? -0.05 : 0;
      if (delta === 0) return;
      e.preventDefault();
      const base = parseFloat(this.el.getAttribute("aria-valuenow") || "50") / 100;
      const next = Math.round(Math.max(0.1, Math.min(0.9, base + delta)) * 1000) / 1000;
      this.el.setAttribute("aria-valuenow", String(Math.round(next * 100)));
      this.pushEvent("resize_split", {
        first_block_id: this.el.dataset.firstBlockId,
        second_block_id: this.el.dataset.secondBlockId,
        direction,
        ratio: next,
      });
    };

    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("pointermove", this.onPointerMove);
    this.el.addEventListener("pointerup", this.onPointerUp);
    this.el.addEventListener("pointercancel", this.onPointerUp);
    this.el.addEventListener("keydown", this.onKeyDown);
  },

  destroyed() {
    if (this.dragging) {
      this.dragging = false;
      document.body.style.userSelect = "";
    }
    this.el.removeEventListener("pointerdown", this.onPointerDown);
    this.el.removeEventListener("pointermove", this.onPointerMove);
    this.el.removeEventListener("pointerup", this.onPointerUp);
    this.el.removeEventListener("pointercancel", this.onPointerUp);
    this.el.removeEventListener("keydown", this.onKeyDown);
  },
};
