const rowSelector = "[data-session-row]";
const handleSelector = "[data-session-drag-handle]";

export const SessionDragHook = {
  mounted() {
    this.onPointerDown = (event) => {
      const handle = event.target.closest(handleSelector);
      if (!handle || event.button !== 0 || !event.isPrimary || this.drag) return;

      handle.setPointerCapture(event.pointerId);
      this.drag = {
        row: handle.closest(rowSelector),
        handle,
        pointerId: event.pointerId,
        generation: this.el.dataset.hostGeneration,
        startX: event.clientX,
        startY: event.clientY,
      };
    };

    this.onPointerMove = (event) => {
      const drag = this.drag;
      if (event.pointerId !== drag?.pointerId) return;
      const { clientX: x, clientY: y } = event;

      if (!drag.active) {
        if (Math.hypot(x - drag.startX, y - drag.startY) < 6) return;
        drag.active = true;
        drag.row.dataset.sessionDragging = "true";
        this.frame = requestAnimationFrame(() => this.scrollDuringDrag());
      }

      drag.x = x;
      drag.y = y;
      this.updateDropTarget(x, y);
    };

    this.onPointerUp = (event) => {
      const drag = this.drag;
      if (event.pointerId !== drag?.pointerId) return;
      if (drag.active) this.updateDropTarget(event.clientX, event.clientY);
      if (this.dropRow) this.move(drag.row, this.dropRow, this.dropRow.dataset.sessionDrop);
      this.stopDrag();
    };

    this.onPointerCancel = (event) => {
      if (event.pointerId === this.drag?.pointerId) this.stopDrag();
    };

    this.onKeyDown = (event) => {
      if (!event.target.closest(handleSelector)) return;
      if (event.key !== "ArrowUp" && event.key !== "ArrowDown") return;
      event.preventDefault();
      const row = event.target.closest(rowSelector);
      const up = event.key === "ArrowUp";
      const target = up ? row.previousElementSibling : row.nextElementSibling;
      if (target?.matches(rowSelector)) this.move(row, target, up ? "before" : "after");
    };

    this.el.addEventListener("pointerdown", this.onPointerDown);
    this.el.addEventListener("pointermove", this.onPointerMove);
    this.el.addEventListener("pointerup", this.onPointerUp);
    this.el.addEventListener("pointercancel", this.onPointerCancel);
    this.el.addEventListener("lostpointercapture", this.onPointerCancel);
    this.el.addEventListener("keydown", this.onKeyDown);
  },

  beforeUpdate() {
    const active = document.activeElement;
    this.focusedHandle = this.el.contains(active) && active.matches(handleSelector) ? active : null;
  },

  updated() {
    if (this.focusedHandle && document.activeElement === document.body &&
        this.el.contains(this.focusedHandle)) {
      this.focusedHandle.focus({ preventScroll: true });
    }

    if (this.drag && (this.drag.generation !== this.el.dataset.hostGeneration ||
        !this.el.contains(this.drag.handle))) {
      this.stopDrag();
    } else if (this.drag?.active) {
      this.drag.row.dataset.sessionDragging = "true";
      this.updateDropTarget(this.drag.x, this.drag.y);
    }
  },

  destroyed() {
    this.stopDrag();
    this.el.removeEventListener("pointerdown", this.onPointerDown);
    this.el.removeEventListener("pointermove", this.onPointerMove);
    this.el.removeEventListener("pointerup", this.onPointerUp);
    this.el.removeEventListener("pointercancel", this.onPointerCancel);
    this.el.removeEventListener("lostpointercapture", this.onPointerCancel);
    this.el.removeEventListener("keydown", this.onKeyDown);
  },

  move(row, target, position) {
    this.pushEvent("reorder_session", {
      session_id: row.dataset.sessionRow,
      target_id: target.dataset.sessionRow,
      position,
      generation: Number(this.el.dataset.hostGeneration),
    });
  },

  updateDropTarget(x, y) {
    const row = document.elementFromPoint(x, y)?.closest(rowSelector);
    if (this.dropRow && this.dropRow !== row) this.clearDropTarget();
    if (!row || row === this.drag.row || !this.el.contains(row)) return;
    const bounds = row.getBoundingClientRect();
    row.dataset.sessionDrop = y < bounds.top + bounds.height / 2 ? "before" : "after";
    this.dropRow = row;
  },

  clearDropTarget() {
    if (this.dropRow) delete this.dropRow.dataset.sessionDrop;
    this.dropRow = null;
  },

  scrollDuringDrag() {
    const { x, y } = this.drag;
    const { top, bottom, left, right } = this.el.getBoundingClientRect();
    if (x >= left && x <= right && y >= top && y <= bottom) {
      const before = this.el.scrollTop;
      if (y < top + 24) this.el.scrollTop -= 8;
      if (y > bottom - 24) this.el.scrollTop += 8;
      if (before !== this.el.scrollTop) this.updateDropTarget(x, y);
    }
    this.frame = requestAnimationFrame(() => this.scrollDuringDrag());
  },

  stopDrag() {
    if (!this.drag) return;
    const { handle, row, pointerId } = this.drag;
    this.drag = null;
    this.clearDropTarget();
    cancelAnimationFrame(this.frame);
    delete row.dataset.sessionDragging;
    if (handle.hasPointerCapture(pointerId)) handle.releasePointerCapture(pointerId);
  },
};
