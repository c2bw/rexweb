/**
 * Pointer drag-and-drop pane rearrangement hook for RexWeb's workspace stage.
 *
 * Dragging a pane by its header bar allows:
 * - Dropping on another pane's left/right/top/bottom edges to move beside it
 *   (`RexEx.Blocks.move/4`), or on its center to swap positions (`RexEx.Blocks.swap/3`).
 * - Dropping on an existing tab in the tab bar to move the pane into that tab.
 * - Dropping on the `+ Tab` button to promote the pane into a new tab.
 */

const INTERACTIVE_SELECTOR = "button, input, textarea, select, a, [data-no-drag]";

export function computePaneDropZone(rect, clientX, clientY, edgeRatio = 0.28) {
  if (!rect || rect.width <= 0 || rect.height <= 0) return "center";
  const rx = Math.max(0, Math.min(1, (clientX - rect.left) / rect.width));
  const ry = Math.max(0, Math.min(1, (clientY - rect.top) / rect.height));
  const distLeft = rx;
  const distRight = 1 - rx;
  const distTop = ry;
  const distBottom = 1 - ry;
  const minDist = Math.min(distLeft, distRight, distTop, distBottom);
  if (minDist >= edgeRatio) return "center";
  if (minDist === distLeft) return "left";
  if (minDist === distRight) return "right";
  if (minDist === distTop) return "top";
  return "bottom";
}

export const PaneDragHook = {
  mounted() {
    this.draggedBlockId = null;
    this.activeDropEl = null;

    this.clearDropIndicators = () => {
      if (this.activeDropEl) {
        delete this.activeDropEl.dataset.dropZone;
        delete this.activeDropEl.dataset.paneDropActive;
        this.activeDropEl = null;
      }
      this.el.querySelectorAll("[data-drop-zone]").forEach((el) => {
        delete el.dataset.dropZone;
      });
      this.el.querySelectorAll("[data-pane-drop-active]").forEach((el) => {
        delete el.dataset.paneDropActive;
      });
    };

    this.clearAllIndicators = () => {
      this.clearDropIndicators();
      delete this.el.dataset.paneDragging;
      this.el.querySelectorAll(".rex-pane-dragging").forEach((el) => {
        el.classList.remove("rex-pane-dragging");
      });
    };

    this.setActiveDrop = (el, zone = null) => {
      if (this.activeDropEl && this.activeDropEl !== el) {
        delete this.activeDropEl.dataset.dropZone;
        delete this.activeDropEl.dataset.paneDropActive;
      }
      this.activeDropEl = el;
      if (zone) {
        el.dataset.dropZone = zone;
      } else {
        el.dataset.paneDropActive = "true";
      }
    };

    this.onDragStart = (e) => {
      const handle = e.target?.closest?.("[data-pane-drag-handle]");
      if (!handle) return;
      if (e.target?.closest?.(INTERACTIVE_SELECTOR)) {
        e.preventDefault();
        return;
      }
      const blockId = handle.dataset.paneDragHandle;
      if (!blockId) return;

      this.draggedBlockId = blockId;
      this.el.dataset.paneDragging = "true";
      handle.closest(".rex-pane")?.classList.add("rex-pane-dragging");

      if (e.dataTransfer) {
        e.dataTransfer.effectAllowed = "move";
        e.dataTransfer.setData("application/x-rexweb-block", blockId);
        e.dataTransfer.setData("text/plain", blockId);
      }
    };

    this.onDragOver = (e) => {
      if (!this.draggedBlockId) return;

      const newTabBtn = e.target?.closest?.("[data-pane-new-tab-drop]");
      if (newTabBtn) {
        e.preventDefault();
        if (e.dataTransfer) e.dataTransfer.dropEffect = "move";
        this.setActiveDrop(newTabBtn);
        return;
      }

      const tab = e.target?.closest?.("[data-window-id]");
      if (tab && tab.dataset.windowId && tab.dataset.windowId !== this.el.dataset.activeWindowId) {
        e.preventDefault();
        if (e.dataTransfer) e.dataTransfer.dropEffect = "move";
        this.setActiveDrop(tab);
        return;
      }

      const pane = e.target?.closest?.("[data-pane-drop-target]");
      if (pane && pane.dataset.paneDropTarget && pane.dataset.paneDropTarget !== this.draggedBlockId) {
        e.preventDefault();
        if (e.dataTransfer) e.dataTransfer.dropEffect = "move";
        const zone = computePaneDropZone(pane.getBoundingClientRect(), e.clientX, e.clientY);
        this.setActiveDrop(pane, zone);
        return;
      }

      this.clearDropIndicators();
    };

    this.onDrop = (e) => {
      if (!this.draggedBlockId) return;
      const blockId = this.draggedBlockId;
      this.draggedBlockId = null;
      this.clearAllIndicators();

      const newTabBtn = e.target?.closest?.("[data-pane-new-tab-drop]");
      if (newTabBtn) {
        e.preventDefault();
        this.pushEvent("move_pane_to_new_window", { block_id: blockId });
        return;
      }

      const tab = e.target?.closest?.("[data-window-id]");
      if (tab && tab.dataset.windowId && tab.dataset.windowId !== this.el.dataset.activeWindowId) {
        e.preventDefault();
        this.pushEvent("move_pane_to_window", {
          block_id: blockId,
          window_id: tab.dataset.windowId,
        });
        return;
      }

      const pane = e.target?.closest?.("[data-pane-drop-target]");
      if (pane && pane.dataset.paneDropTarget && pane.dataset.paneDropTarget !== blockId) {
        e.preventDefault();
        const zone = computePaneDropZone(pane.getBoundingClientRect(), e.clientX, e.clientY);
        this.pushEvent("drop_pane", {
          block_id: blockId,
          target_block_id: pane.dataset.paneDropTarget,
          zone,
        });
      }
    };

    this.onDragLeave = (e) => {
      if (!this.draggedBlockId) return;
      if (!e.relatedTarget || !this.el.contains(e.relatedTarget)) {
        this.clearDropIndicators();
      }
    };

    this.onDragEnd = () => {
      this.draggedBlockId = null;
      this.clearAllIndicators();
    };

    this.el.addEventListener("dragstart", this.onDragStart);
    this.el.addEventListener("dragover", this.onDragOver);
    this.el.addEventListener("dragleave", this.onDragLeave);
    this.el.addEventListener("drop", this.onDrop);
    this.el.addEventListener("dragend", this.onDragEnd);
  },

  destroyed() {
    this.clearAllIndicators?.();
    this.el.removeEventListener("dragstart", this.onDragStart);
    this.el.removeEventListener("dragover", this.onDragOver);
    this.el.removeEventListener("dragleave", this.onDragLeave);
    this.el.removeEventListener("drop", this.onDrop);
    this.el.removeEventListener("dragend", this.onDragEnd);
  },
};
