/**
 * Pointer drag-and-drop tab reordering hook for RexWeb's workspace tab bar.
 *
 * Uses native HTML5 drag-and-drop with zero external dependencies and delegates
 * authoritative tab ordering to LiveView `reorder_window` -> `RexEx.Windows.move/4`.
 */

export const TabDragHook = {
  mounted() {
    this.draggedId = null;

    this.clearDropIndicators = () => {
      this.el.querySelectorAll("[data-window-id]").forEach((el) => {
        el.classList.remove("border-l-2", "border-l-emerald-400", "border-r-2", "border-r-emerald-400");
      });
    };

    this.clearAllIndicators = () => {
      this.clearDropIndicators();
      this.el.querySelectorAll("[data-window-id]").forEach((el) => {
        el.classList.remove("opacity-50");
      });
    };

    this.onDragStart = (e) => {
      const tab = e.target.closest?.("[data-window-id]");
      if (!tab) return;
      this.draggedId = tab.dataset.windowId;
      tab.classList.add("opacity-50");
      if (e.dataTransfer) {
        e.dataTransfer.effectAllowed = "move";
        e.dataTransfer.setData("text/plain", this.draggedId);
      }
    };

    this.onDragOver = (e) => {
      if (!this.draggedId) return;
      const tab = e.target.closest?.("[data-window-id]");
      if (!tab || tab.dataset.windowId === this.draggedId) return;
      e.preventDefault();
      if (e.dataTransfer) e.dataTransfer.dropEffect = "move";
      this.clearDropIndicators();
      const rect = tab.getBoundingClientRect();
      const dropAfter = e.clientX > rect.left + rect.width / 2;
      if (dropAfter) {
        tab.classList.add("border-r-2", "border-r-emerald-400");
      } else {
        tab.classList.add("border-l-2", "border-l-emerald-400");
      }
    };

    this.onDrop = (e) => {
      if (!this.draggedId) return;
      const tab = e.target.closest?.("[data-window-id]");
      const draggedId = this.draggedId;
      this.draggedId = null;
      this.clearAllIndicators();
      if (!tab || tab.dataset.windowId === draggedId) return;
      e.preventDefault();
      const rect = tab.getBoundingClientRect();
      const dropAfter = e.clientX > rect.left + rect.width / 2;
      let beforeId = tab.dataset.windowId;
      if (dropAfter) {
        const nextTab = tab.nextElementSibling?.closest?.("[data-window-id]") || null;
        beforeId = nextTab ? nextTab.dataset.windowId : null;
      }
      if (beforeId === draggedId) return;
      this.pushEvent("reorder_window", {
        window_id: draggedId,
        before_window_id: beforeId,
      });
    };

    this.onDragLeave = (e) => {
      if (!this.draggedId) return;
      if (!e.relatedTarget || !this.el.contains(e.relatedTarget)) {
        this.clearDropIndicators();
      }
    };

    this.onDragEnd = () => {
      this.draggedId = null;
      this.clearAllIndicators();
    };

    this.el.addEventListener("dragstart", this.onDragStart);
    this.el.addEventListener("dragover", this.onDragOver);
    this.el.addEventListener("dragleave", this.onDragLeave);
    this.el.addEventListener("drop", this.onDrop);
    this.el.addEventListener("dragend", this.onDragEnd);
  },

  destroyed() {
    this.el.removeEventListener("dragstart", this.onDragStart);
    this.el.removeEventListener("dragover", this.onDragOver);
    this.el.removeEventListener("dragleave", this.onDragLeave);
    this.el.removeEventListener("drop", this.onDrop);
    this.el.removeEventListener("dragend", this.onDragEnd);
  },
};
