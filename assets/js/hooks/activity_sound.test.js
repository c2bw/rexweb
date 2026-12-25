import test from "node:test";
import assert from "node:assert/strict";
import {
  DEFAULT_SOUND_PREFS,
  SOUND_PRESETS,
  readSoundPrefs,
  selectSoundCue,
  handleActivitySoundEvent,
  playSoundPreview,
  resetSoundTestState,
} from "./activity_sound.js";

function memoryStorage(initial = {}) {
  const data = new Map(Object.entries(initial));
  return {
    getItem(k) {
      return data.has(k) ? data.get(k) : null;
    },
    setItem(k, v) {
      data.set(k, String(v));
    },
    removeItem(k) {
      data.delete(k);
    },
  };
}

function fakeAudioContext(state = "running") {
  const scheduled = [];
  let resumed = 0;

  return {
    state,
    currentTime: 1.0,
    destination: { kind: "destination" },
    scheduled,
    get resumed() {
      return resumed;
    },
    resume() {
      resumed += 1;
      this.state = "running";
      return Promise.resolve();
    },
    createOscillator() {
      const osc = {
        type: "sine",
        freqs: [],
        startedAt: null,
        stoppedAt: null,
        connectedTo: null,
        frequency: {
          setValueAtTime(val, t) {
            osc.freqs.push({ val, t });
          },
        },
        connect(dest) {
          osc.connectedTo = dest;
        },
        disconnect() {},
        start(t) {
          osc.startedAt = t;
        },
        stop(t) {
          osc.stoppedAt = t;
        },
      };
      scheduled.push(osc);
      return osc;
    },
    createGain() {
      return {
        gain: {
          setValueAtTime() {},
          linearRampToValueAtTime() {},
          exponentialRampToValueAtTime() {},
        },
        connect() {},
        disconnect() {},
      };
    },
  };
}

test("readSoundPrefs returns safe defaults and sanitizes invalid localStorage entries", () => {
  assert.deepEqual(readSoundPrefs(memoryStorage()), DEFAULT_SOUND_PREFS);

  const custom = memoryStorage({
    "rexweb:sound_enabled": "true",
    "rexweb:sound_on_done": "false",
    "rexweb:sound_on_attention": "true",
    "rexweb:sound_scope": "unfocused",
    "rexweb:sound_preset": "bell",
    "rexweb:sound_volume": "85",
  });
  assert.deepEqual(readSoundPrefs(custom), {
    sound_enabled: true,
    sound_on_done: false,
    sound_on_attention: true,
    sound_scope: "unfocused",
    sound_preset: "bell",
    sound_volume: 85,
  });

  const invalid = memoryStorage({
    "rexweb:sound_enabled": "true",
    "rexweb:sound_scope": "invalid",
    "rexweb:sound_preset": "airhorn",
    "rexweb:sound_volume": "999",
  });
  assert.deepEqual(readSoundPrefs(invalid), {
    sound_enabled: true,
    sound_on_done: true,
    sound_on_attention: true,
    sound_scope: "always",
    sound_preset: "chime",
    sound_volume: 100,
  });
});

test("selectSoundCue respects master toggle, per-cue toggles, focus scope, and prioritizes attention over done", () => {
  const focusedDoc = { hidden: false, hasFocus: () => true };
  const backgroundDoc = { hidden: true, hasFocus: () => false };

  const transitions = [
    { id: "local:b1:done:done", cue: "done", block_id: "b1", focused_pane: true },
    { id: "local:b2:attention:blocked", cue: "attention", block_id: "b2", focused_pane: false },
  ];

  // Disabled by default
  assert.equal(selectSoundCue(transitions, DEFAULT_SOUND_PREFS, { doc: focusedDoc }), null);

  // Enabled: attention wins over done in the same batch
  const enabled = { ...DEFAULT_SOUND_PREFS, sound_enabled: true };
  assert.deepEqual(selectSoundCue(transitions, enabled, { doc: focusedDoc }), {
    cue: "attention",
    dedupeKey: "local:b2:attention:blocked",
  });

  // Attention toggle off -> falls back to done
  assert.deepEqual(
    selectSoundCue(transitions, { ...enabled, sound_on_attention: false }, { doc: focusedDoc }),
    {
      cue: "done",
      dedupeKey: "local:b1:done:done",
    }
  );

  // Unfocused scope suppresses focused pane when tab is active & focused
  const focusedOnly = [{ id: "local:b1:done:done", cue: "done", block_id: "b1", focused_pane: true }];
  assert.equal(
    selectSoundCue(focusedOnly, { ...enabled, sound_scope: "unfocused" }, { doc: focusedDoc }),
    null
  );

  // Unfocused scope plays when tab is hidden even if the pane was focused
  assert.deepEqual(
    selectSoundCue(focusedOnly, { ...enabled, sound_scope: "unfocused" }, { doc: backgroundDoc }),
    {
      cue: "done",
      dedupeKey: "local:b1:done:done",
    }
  );
});

test("handleActivitySoundEvent synthesizes Web Audio tones, resumes suspended context, and deduplicates across tabs", async () => {
  resetSoundTestState();
  const storage = memoryStorage({
    "rexweb:sound_enabled": "true",
    "rexweb:sound_preset": "chime",
    "rexweb:sound_volume": "70",
  });
  let clock = 10_000;
  const ctx = fakeAudioContext("suspended");
  const payload = {
    transitions: [{ id: "local:b1:attention:error", cue: "attention", focused_pane: true }],
  };

  assert.equal(
    await handleActivitySoundEvent(payload, {
      storage,
      audioContext: ctx,
      doc: { hidden: false, hasFocus: () => true },
      now: () => clock,
    }),
    true
  );
  assert.equal(ctx.resumed, 1);
  assert.equal(ctx.scheduled.length, SOUND_PRESETS.chime.attention.length);

  // Second tab receiving the same transition within 800ms is deduplicated
  clock += 100;
  assert.equal(
    await handleActivitySoundEvent(payload, {
      storage,
      audioContext: ctx,
      doc: { hidden: false, hasFocus: () => true },
      now: () => clock,
    }),
    false
  );
  assert.equal(ctx.scheduled.length, SOUND_PRESETS.chime.attention.length);

  // After dedupe window elapses, a new cue plays cleanly
  clock += 1000;
  assert.equal(
    await handleActivitySoundEvent(
      { transitions: [{ id: "local:b1:done:done", cue: "done", focused_pane: true }] },
      {
        storage,
        audioContext: ctx,
        doc: { hidden: false, hasFocus: () => true },
        now: () => clock,
      }
    ),
    true
  );
  assert.equal(
    ctx.scheduled.length,
    SOUND_PRESETS.chime.attention.length + SOUND_PRESETS.chime.done.length
  );
});

// Separate module instances give each simulated tab its own in-memory state;
// only the storage object is shared, as localStorage is between real tabs.
async function openTwoTabs(name) {
  const first = await import(`./activity_sound.js?${name}-first`);
  const second = await import(`./activity_sound.js?${name}-second`);
  const storage = memoryStorage({ "rexweb:sound_enabled": "true" });
  return { first, second, storage };
}

const attentionPayload = {
  transitions: [{ id: "local:b1:attention:blocked", cue: "attention", focused_pane: false }],
};
const attentionNotes = SOUND_PRESETS.chime.attention.length;

test("a tab without an audio context leaves the alert for a tab that can play", async () => {
  const { first, second, storage } = await openTwoTabs("no-context");
  const ctx = fakeAudioContext();

  // Node has no AudioContext, so the first tab cannot obtain one.
  assert.equal(await first.handleActivitySoundEvent(attentionPayload, { storage, now: () => 10_000 }), false);
  assert.equal(
    await second.handleActivitySoundEvent(attentionPayload, { storage, audioContext: ctx, now: () => 10_010 }),
    true
  );
  assert.equal(ctx.scheduled.length, attentionNotes);
});

test("an autoplay-blocked tab leaves the alert for a tab that can play and never plays it late", async () => {
  const { first, second, storage } = await openTwoTabs("blocked");
  let clock = 10_000;
  const now = () => clock;
  const blocked = fakeAudioContext("suspended");
  let allowPlayback;
  blocked.resume = () =>
    new Promise((resolve) => {
      allowPlayback = () => {
        blocked.state = "running";
        resolve();
      };
    });
  const ready = fakeAudioContext();

  const firstResult = first.handleActivitySoundEvent(attentionPayload, {
    storage,
    audioContext: blocked,
    now,
  });
  clock += 10;
  assert.equal(
    await second.handleActivitySoundEvent(attentionPayload, { storage, audioContext: ready, now }),
    true
  );
  assert.equal(ready.scheduled.length, attentionNotes);

  // A gesture much later resumes the first tab; the old alert must stay silent.
  clock += 60_000;
  allowPlayback();
  assert.equal(await firstResult, false);
  assert.equal(blocked.scheduled.length, 0);
});

test("a tab whose resume is rejected leaves the alert for a tab that can play", async () => {
  const { first, second, storage } = await openTwoTabs("rejected");
  const rejected = fakeAudioContext("suspended");
  rejected.resume = () => Promise.reject(new Error("NotAllowedError"));
  const ready = fakeAudioContext();

  assert.equal(
    await first.handleActivitySoundEvent(attentionPayload, { storage, audioContext: rejected, now: () => 10_000 }),
    false
  );
  assert.equal(
    await second.handleActivitySoundEvent(attentionPayload, { storage, audioContext: ready, now: () => 10_010 }),
    true
  );
  assert.equal(rejected.scheduled.length, 0);
  assert.equal(ready.scheduled.length, attentionNotes);
});

test("two tabs that can both play sound the alert once", async () => {
  const { first, second, storage } = await openTwoTabs("both-ready");
  const suspended = fakeAudioContext("suspended");
  const ready = fakeAudioContext();
  const now = () => 10_000;

  // The first tab is still resuming when the second one claims the alert.
  const results = await Promise.all([
    first.handleActivitySoundEvent(attentionPayload, { storage, audioContext: suspended, now }),
    second.handleActivitySoundEvent(attentionPayload, { storage, audioContext: ready, now }),
  ]);
  assert.deepEqual(results, [false, true]);
  assert.equal(suspended.scheduled.length + ready.scheduled.length, attentionNotes);
});

test("playSoundPreview plays all presets even when master sound toggle is off", () => {
  resetSoundTestState();
  const storage = memoryStorage({ "rexweb:sound_enabled": "false", "rexweb:sound_volume": "50" });

  for (const preset of ["chime", "bell", "soft"]) {
    for (const cue of ["done", "attention"]) {
      const ctx = fakeAudioContext();
      assert.equal(playSoundPreview(cue, { sound_preset: preset }, { storage, audioContext: ctx }), true);
      assert.equal(ctx.scheduled.length, SOUND_PRESETS[preset][cue].length);
    }
  }
});
