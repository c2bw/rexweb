/**
 * Drag-to-resize split pane divider hook.
 * Previews split ratio smoothly in CSS during pointer drag, then commits the
 * verified normalized ratio (0.1..0.9) to LiveView -> Rex `Blocks.resize/5`
 * on pointer release.
 */
export const SplitPaneHook = {
  mounted() {
    this.dragging = false;
    this.pointerId = null;
    this.initialBeforeFlex = "";
    this.initialAfterFlex = "";

    this.restoreFlex = () => {
      const beforeEl = this.el.previousElementSibling;
      const afterEl = this.el.nextElementSibling;
      if (beforeEl) beforeEl.style.flex = this.initialBeforeFlex;
      if (afterEl) afterEl.style.flex = this.initialAfterFlex;
    };

    this.finishDrag = (e, commit) => {
      if (!this.dragging || (e && this.pointerId !== null && e.pointerId !== this.pointerId)) return;
      const pointerId = this.pointerId;
      const ratio = this.currentRatio;
      this.dragging = false;
      this.pointerId = null;
      this.currentRatio = null;
      if (pointerId !== null) {
        try {
          this.el.releasePointerCapture(pointerId);
        } catch {
          // ignore
        }
      }
      document.body.style.userSelect = "";

      if (commit && typeof ratio === "number") {
        this.pushEvent("resize_split", {
          first_block_id: this.el.dataset.firstBlockId,
          second_block_id: this.el.dataset.secondBlockId,
          direction: this.el.dataset.direction,
          ratio,
        });
      } else {
        this.restoreFlex();
      }
    };

    this.onPointerDown = (e) => {
      if (e.button !== 0 || !e.isPrimary) return;
      e.preventDefault();
      this.dragging = true;
      this.pointerId = e.pointerId;
      this.currentRatio = null;
      const beforeEl = this.el.previousElementSibling;
      const afterEl = this.el.nextElementSibling;
      this.initialBeforeFlex = beforeEl?.style.flex || "";
      this.initialAfterFlex = afterEl?.style.flex || "";
      this.el.setPointerCapture(e.pointerId);
      document.body.style.userSelect = "none";
    };

    this.onPointerMove = (e) => {
      if (!this.dragging || e.pointerId !== this.pointerId) return;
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

    this.onPointerUp = (e) => this.finishDrag(e, true);
    this.onPointerCancel = (e) => this.finishDrag(e, false);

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
    this.el.addEventListener("pointercancel", this.onPointerCancel);
    this.el.addEventListener("lostpointercapture", this.onPointerCancel);
    this.el.addEventListener("keydown", this.onKeyDown);
  },

  destroyed() {
    if (this.dragging) {
      this.dragging = false;
      this.pointerId = null;
      document.body.style.userSelect = "";
    }
    this.el.removeEventListener("pointerdown", this.onPointerDown);
    this.el.removeEventListener("pointermove", this.onPointerMove);
    this.el.removeEventListener("pointerup", this.onPointerUp);
    this.el.removeEventListener("pointercancel", this.onPointerCancel);
    this.el.removeEventListener("lostpointercapture", this.onPointerCancel);
    this.el.removeEventListener("keydown", this.onKeyDown);
  },
};
