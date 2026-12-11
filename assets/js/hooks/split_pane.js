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

    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("pointermove", this.onPointerMove);
    this.el.addEventListener("pointerup", this.onPointerUp);
    this.el.addEventListener("pointercancel", this.onPointerUp);
  },

  destroyed() {
    this.el.removeEventListener("pointerdown", this.onPointerDown);
    this.el.removeEventListener("pointermove", this.onPointerMove);
    this.el.removeEventListener("pointerup", this.onPointerUp);
    this.el.removeEventListener("pointercancel", this.onPointerUp);
  },
};
