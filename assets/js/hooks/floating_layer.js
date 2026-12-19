const arrowSteps = {
  ArrowLeft: [-0.025, 0],
  ArrowRight: [0.025, 0],
  ArrowUp: [0, -0.025],
  ArrowDown: [0, 0.025],
};

export const FloatingLayerHook = {
  mounted() {
    this.handle = this.el.querySelector("[data-layer-drag-handle]");

    this.pointerDown = (event) => {
      if (event.button !== 0 || this.drag || this.pending) return;
      this.drag = {
        id: event.pointerId,
        startX: event.clientX,
        startY: event.clientY,
        bounds: this.bounds(),
      };
      this.handle.setPointerCapture(event.pointerId);
    };
    this.pointerMove = (event) => {
      if (this.drag?.id !== event.pointerId) return;
      const { width, height } = this.el.parentElement.getBoundingClientRect();
      if (!width || !height) return;
      const { startX, startY, bounds } = this.drag;
      this.drag.position = this.clamp(
        bounds[0] + (event.clientX - startX) / width,
        bounds[1] + (event.clientY - startY) / height,
      );
      this.renderPosition();
    };
    this.pointerEnd = (event) => {
      if (this.drag?.id !== event.pointerId) return;
      const { position } = this.drag;
      this.drag = null;
      if (event.type === "pointerup" && position) this.commit(position);
      else this.renderPosition();
    };
    this.keyDown = (event) => {
      const step = arrowSteps[event.key];
      if (!step || event.altKey || event.ctrlKey || event.metaKey) return;
      event.preventDefault();
      if (this.pending || this.drag) return;
      const [x, y] = this.bounds();
      this.commit(this.clamp(x + step[0], y + step[1]));
    };
    this.listeners = {
      pointerdown: this.pointerDown,
      pointermove: this.pointerMove,
      pointerup: this.pointerEnd,
      pointercancel: this.pointerEnd,
      lostpointercapture: this.pointerEnd,
      keydown: this.keyDown,
    };
    for (const [name, listener] of Object.entries(this.listeners)) {
      this.handle.addEventListener(name, listener);
    }
  },

  bounds() {
    return this.el.dataset.bounds.split(",").map(Number);
  },

  clamp(x, y) {
    const [, , width, height] = this.bounds();
    return [
      Math.max(0, Math.min(1 - width, x)),
      Math.max(0, Math.min(1 - height, y)),
    ];
  },

  renderPosition() {
    const [x, y] = this.drag?.position || this.pending || this.bounds();
    this.el.style.left = `${x * 100}%`;
    this.el.style.top = `${y * 100}%`;
  },

  commit([x, y]) {
    const [oldX, oldY] = this.bounds();
    if (x === oldX && y === oldY) return;
    this.pending = [x, y];
    this.renderPosition();
    this.pushEvent("layer_move", { layer_id: this.el.dataset.layerId, x, y }, () => {
      this.pending = null;
      this.renderPosition();
    });
  },

  updated() {
    if (this.drag || this.pending) this.renderPosition();
  },

  disconnected() {
    this.drag = null;
    this.pending = null;
    this.renderPosition();
  },

  destroyed() {
    for (const [name, listener] of Object.entries(this.listeners)) {
      this.handle.removeEventListener(name, listener);
    }
  },
};
