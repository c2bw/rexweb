import {test} from "node:test"
import assert from "node:assert/strict"
import {installDoneDrainSync} from "./done_drain.js"

function makeBadge({recent = false, animationName = "rex-done-drain"} = {}) {
  const animation = {animationName, currentTime: 0}
  const attributes = new Set(recent ? ["data-recent-done"] : [])
  return {
    nodeType: 1,
    animation,
    setRecent: value => value ? attributes.add("data-recent-done") : attributes.delete("data-recent-done"),
    hasAttribute: name => attributes.has(name),
    querySelectorAll: () => [],
    getAnimations: options => options?.subtree ? [animation] : [],
  }
}

function setup(t, badges, {hidden = true} = {}) {
  const env = {clock: 1_000, observer: null}
  const listeners = {}
  const doc = {
    hidden,
    documentElement: {},
    querySelectorAll: () => badges.filter(badge => badge.hasAttribute("data-recent-done")),
    addEventListener: (type, fn) => listeners[type] = fn,
    removeEventListener: type => delete listeners[type],
  }
  class FakeObserver {
    constructor(callback) { this.callback = callback; env.observer = this }
    observe(_target, options) { this.options = options }
    disconnect() { this.disconnected = true }
  }
  const remove = installDoneDrainSync(doc, {now: () => env.clock, Observer: FakeObserver})
  t.after(remove)
  return Object.assign(env, {
    doc,
    listeners,
    remove,
    mark(badge, recent) {
      badge.setRecent(recent)
      env.observer.callback([{type: "attributes", target: badge, addedNodes: []}])
    },
    insert(node) {
      env.observer.callback([{type: "childList", target: {}, addedNodes: [node]}])
    },
    setHidden(value) {
      doc.hidden = value
      listeners.visibilitychange()
    },
  })
}

test("a drain that began in a hidden tab resumes at the real elapsed time", t => {
  const badge = makeBadge()
  const env = setup(t, [badge])
  env.mark(badge, true)
  env.clock += 20_000
  env.setHidden(false)
  assert.equal(badge.animation.currentTime, 20_000)
})

test("badges inserted or already present while hidden are synced", t => {
  const present = makeBadge({recent: true})
  const inserted = makeBadge({recent: true})
  const env = setup(t, [present])
  env.clock += 5_000
  env.insert({nodeType: 1, hasAttribute: () => false, querySelectorAll: () => [inserted]})
  env.insert({nodeType: 3})
  env.clock += 5_000
  // The document query sees both badges once the subtree is attached.
  env.doc.querySelectorAll = () => [present, inserted]
  env.setHidden(false)
  assert.equal(present.animation.currentTime, 10_000)
  assert.equal(inserted.animation.currentTime, 5_000)
})

test("a badge that finishes again is timed from its latest completion", t => {
  const badge = makeBadge()
  const env = setup(t, [badge])
  env.mark(badge, true)
  env.clock += 8_000
  env.mark(badge, false)
  env.mark(badge, true)
  env.clock += 3_000
  env.setHidden(false)
  assert.equal(badge.animation.currentTime, 3_000)
})

test("hiding the tab and unrelated animations are left alone", t => {
  const badge = makeBadge({recent: true})
  const other = makeBadge({recent: true, animationName: "rex-spin"})
  const env = setup(t, [badge, other], {hidden: false})
  env.clock += 4_000
  env.setHidden(true)
  assert.equal(badge.animation.currentTime, 0)
  env.setHidden(false)
  assert.equal(badge.animation.currentTime, 4_000)
  assert.equal(other.animation.currentTime, 0)
})

test("cleanup stops observing and listening", t => {
  const env = setup(t, [])
  env.remove()
  assert.equal(env.observer.disconnected, true)
  assert.equal(env.listeners.visibilitychange, undefined)
})
