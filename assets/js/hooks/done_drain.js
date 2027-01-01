const ATTRIBUTE = "data-recent-done"
const ANIMATION = "rex-done-drain"

/**
 * Keep the "recently done" drain in step with real time.
 *
 * Browsers only start CSS animations when they render, so a badge that turns
 * done in a hidden tab would begin draining on return while the server still
 * clears it on schedule. Record when each badge was marked and seek its
 * animation to the elapsed time once the tab is visible again.
 */
export function installDoneDrainSync(
  doc = document,
  {now = Date.now, Observer = MutationObserver} = {},
) {
  const startedAt = new WeakMap()

  const track = el => {
    if (!el.hasAttribute(ATTRIBUTE)) startedAt.delete(el)
    else if (!startedAt.has(el)) startedAt.set(el, now())
  }

  const observer = new Observer(mutations => {
    for (const {type, target, addedNodes} of mutations) {
      if (type === "attributes") {
        track(target)
        continue
      }
      for (const node of addedNodes) {
        if (node.nodeType !== 1) continue
        track(node)
        node.querySelectorAll(`[${ATTRIBUTE}]`).forEach(track)
      }
    }
  })

  const onVisibilityChange = () => {
    if (doc.hidden) return
    for (const el of doc.querySelectorAll(`[${ATTRIBUTE}]`)) {
      const start = startedAt.get(el)
      if (start === undefined) continue
      // `subtree` is required to reach the ::before pseudo-element.
      for (const animation of el.getAnimations({subtree: true})) {
        if (animation.animationName === ANIMATION) {
          animation.currentTime = Math.max(0, now() - start)
        }
      }
    }
  }

  doc.querySelectorAll(`[${ATTRIBUTE}]`).forEach(track)
  observer.observe(doc.documentElement, {
    subtree: true,
    childList: true,
    attributes: true,
    attributeFilter: [ATTRIBUTE],
  })
  doc.addEventListener("visibilitychange", onVisibilityChange)

  return () => {
    observer.disconnect()
    doc.removeEventListener("visibilitychange", onVisibilityChange)
  }
}
