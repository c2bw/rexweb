const patches = new WeakMap();

function within(container, selector) {
  const elements = Array.from(container.querySelectorAll(selector));
  if (container.matches(selector)) elements.unshift(container);
  return elements;
}

/**
 * Synchronously mirrors the server-rendered `data-page-title` onto `document.title`.
 *
 * Phoenix LiveView defers `putTitle` via `window.requestAnimationFrame`, which
 * browsers pause while a tab is in the background. Updating `document.title`
 * directly on patch keeps background browser tab titles accurate immediately.
 */
export function syncDocumentTitle(element, doc = globalThis.document) {
  const title = element?.dataset?.pageTitle;
  if (!doc || typeof title !== "string" || title.trim() === "") return false;
  if (doc.title !== title) {
    doc.title = title;
    return true;
  }
  return false;
}

export const workspacePatchState = {
  onPatchStart(container) {
    const scroll = within(container, "[data-preserve-scroll]").map((element) => ({
      element,
      context: element.dataset.preserveScroll,
      top: element.scrollTop,
      left: element.scrollLeft,
    }));
    const choices = within(container, "select[data-preserve-choice]").map((element) => ({
      element,
      value: element.value,
    }));
    patches.set(container, { scroll, choices });
  },

  onPatchEnd(container) {
    const patch = patches.get(container);
    if (!patch) return;
    patches.delete(container);

    for (const { element, value } of patch.choices) {
      if (element.isConnected && element.value !== value &&
          Array.from(element.options).some((option) => option.value === value && !option.disabled)) {
        element.value = value;
      }
    }
    for (const { element, context, top, left } of patch.scroll) {
      if (!element.isConnected || element.dataset.preserveScroll !== context) continue;
      if (element.scrollTop !== top) element.scrollTop = top;
      if (element.scrollLeft !== left) element.scrollLeft = left;
    }
  },
};
