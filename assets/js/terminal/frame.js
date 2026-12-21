// esbuild injects this binding without mutating window. Ghostty 0.4.0
// schedules the supplied write callback directly after WASM ingestion.
// Only those callbacks need a fallback when the browser suspends frames.
const completions = new WeakSet();
const FRAME_FALLBACK_MS = 100;

export function rendererCompletion(callback) {
  if (callback) completions.add(callback);
  return callback;
}

export function requestAnimationFrame(callback) {
  if (completions.delete(callback)) return scheduleFrame(callback);
  return globalThis.requestAnimationFrame(callback);
}

export function scheduleFrame(callback) {
  if ((typeof document !== "undefined" && document.hidden) || typeof globalThis.requestAnimationFrame !== "function") {
    setTimeout(callback, 0);
    return;
  }
  let done = false;
  let rafId = null;
  let timerId = null;
  const run = () => {
    if (done) return;
    done = true;
    if (rafId !== null && typeof cancelAnimationFrame === "function") {
      cancelAnimationFrame(rafId);
    }
    if (timerId !== null) clearTimeout(timerId);
    callback();
  };
  rafId = globalThis.requestAnimationFrame(run);
  timerId = setTimeout(run, FRAME_FALLBACK_MS);
  return rafId;
}
