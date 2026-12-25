/**
 * Local Web Audio notification cues for RexWeb program-status transitions.
 *
 * Security & architecture invariants:
 * - Pure browser-side synthesis via Web Audio API: zero external audio assets
 *   or CDN requests, fully compatible with strict `default-src 'self'` CSP.
 * - Consumes only redacted control-plane transition metadata (`working -> done`
 *   and `working -> blocked/error`), never terminal output.
 * - Respects opt-in browser preferences, focus scope, priority coalescing
 *   (`attention` over `done`), and cross-tab deduplication.
 */

export const SOUND_PREF_KEYS = [
  "sound_enabled",
  "sound_on_done",
  "sound_on_attention",
  "sound_scope",
  "sound_preset",
  "sound_volume",
];

export const DEFAULT_SOUND_PREFS = Object.freeze({
  sound_enabled: false,
  sound_on_done: true,
  sound_on_attention: true,
  sound_scope: "always",
  sound_preset: "chime",
  sound_volume: 60,
});

const ALLOWED_SCOPES = new Set(["always", "unfocused"]);
const ALLOWED_PRESETS = new Set(["chime", "bell", "soft"]);
const LAST_PLAYED_KEY = "rexweb:sound_last_played";
const DEDUPE_WINDOW_MS = 800;
const BURST_COOLDOWN_MS = 250;
// Must stay below DEDUPE_WINDOW_MS so a late-resuming tab still sees another tab's claim.
const MAX_RESUME_DELAY_MS = 400;
const MAX_GAIN = 0.22;

/**
 * Curated synthesizer note definitions per preset and cue.
 * Each note: { freq, offset, duration, gain, type }
 */
export const SOUND_PRESETS = Object.freeze({
  chime: {
    done: [
      { freq: 523.25, offset: 0.0, duration: 0.2, gain: 0.85, type: "sine" },
      { freq: 783.99, offset: 0.095, duration: 0.34, gain: 1.0, type: "sine" },
    ],
    attention: [
      { freq: 659.25, offset: 0.0, duration: 0.14, gain: 0.9, type: "triangle" },
      { freq: 493.88, offset: 0.13, duration: 0.14, gain: 0.85, type: "triangle" },
      { freq: 659.25, offset: 0.27, duration: 0.24, gain: 1.0, type: "triangle" },
    ],
  },
  bell: {
    done: [
      { freq: 698.46, offset: 0.0, duration: 0.36, gain: 0.9, type: "sine" },
      { freq: 1046.5, offset: 0.0, duration: 0.28, gain: 0.35, type: "sine" },
    ],
    attention: [
      { freq: 587.33, offset: 0.0, duration: 0.13, gain: 0.9, type: "triangle" },
      { freq: 880.0, offset: 0.11, duration: 0.16, gain: 0.95, type: "sine" },
      { freq: 587.33, offset: 0.28, duration: 0.13, gain: 0.85, type: "triangle" },
      { freq: 880.0, offset: 0.39, duration: 0.22, gain: 0.95, type: "sine" },
    ],
  },
  soft: {
    done: [
      { freq: 440.0, offset: 0.0, duration: 0.18, gain: 0.7, type: "sine" },
      { freq: 659.25, offset: 0.085, duration: 0.26, gain: 0.75, type: "sine" },
    ],
    attention: [
      { freq: 392.0, offset: 0.0, duration: 0.15, gain: 0.75, type: "sine" },
      { freq: 587.33, offset: 0.16, duration: 0.22, gain: 0.8, type: "sine" },
    ],
  },
});

let sharedAudioContext = null;
let memoryLastPlayed = { key: "", at: 0 };

function defaultStorage() {
  try {
    return typeof localStorage !== "undefined" ? localStorage : null;
  } catch {
    return null;
  }
}

function readBool(storage, key, fallback) {
  if (!storage) return fallback;
  try {
    const raw = storage.getItem(`rexweb:${key}`);
    if (raw === null || raw === undefined) return fallback;
    return raw === "true";
  } catch {
    return fallback;
  }
}

function readString(storage, key, allowed, fallback) {
  if (!storage) return fallback;
  try {
    const raw = storage.getItem(`rexweb:${key}`);
    return typeof raw === "string" && allowed.has(raw) ? raw : fallback;
  } catch {
    return fallback;
  }
}

function readVolume(storage, fallback = DEFAULT_SOUND_PREFS.sound_volume) {
  if (!storage) return fallback;
  try {
    const raw = storage.getItem("rexweb:sound_volume");
    if (raw === null || raw === undefined) return fallback;
    const n = parseInt(raw, 10);
    return Number.isFinite(n) ? Math.max(0, Math.min(100, n)) : fallback;
  } catch {
    return fallback;
  }
}

export function readSoundPrefs(storage = defaultStorage()) {
  return {
    sound_enabled: readBool(storage, "sound_enabled", DEFAULT_SOUND_PREFS.sound_enabled),
    sound_on_done: readBool(storage, "sound_on_done", DEFAULT_SOUND_PREFS.sound_on_done),
    sound_on_attention: readBool(
      storage,
      "sound_on_attention",
      DEFAULT_SOUND_PREFS.sound_on_attention
    ),
    sound_scope: readString(storage, "sound_scope", ALLOWED_SCOPES, DEFAULT_SOUND_PREFS.sound_scope),
    sound_preset: readString(
      storage,
      "sound_preset",
      ALLOWED_PRESETS,
      DEFAULT_SOUND_PREFS.sound_preset
    ),
    sound_volume: readVolume(storage),
  };
}

export function getAudioContext(AudioContextCtor = null) {
  const Ctor =
    AudioContextCtor ||
    (typeof globalThis !== "undefined" &&
      (globalThis.AudioContext || globalThis.webkitAudioContext));
  if (!Ctor) return null;

  if (AudioContextCtor) {
    return new Ctor();
  }

  if (!sharedAudioContext || sharedAudioContext.state === "closed") {
    try {
      sharedAudioContext = new Ctor();
    } catch {
      return null;
    }
  }
  return sharedAudioContext;
}

export function unlockAudioContext(ctx = null) {
  const audioCtx = ctx || getAudioContext();
  if (!audioCtx) return null;
  if (audioCtx.state === "suspended" && typeof audioCtx.resume === "function") {
    try {
      const p = audioCtx.resume();
      if (p && typeof p.catch === "function") p.catch(() => {});
    } catch {
      // Autoplay policies may reject outside user gestures; retry on next gesture.
    }
  }
  return audioCtx;
}

export function installAudioUnlockListeners(target = typeof window !== "undefined" ? window : null) {
  if (!target || typeof target.addEventListener !== "function") {
    return () => {};
  }

  const events = ["pointerdown", "keydown"];
  const onGesture = () => {
    const ctx = unlockAudioContext();
    if (ctx && ctx.state === "running") {
      cleanup();
    }
  };

  const cleanup = () => {
    for (const evt of events) {
      target.removeEventListener(evt, onGesture, true);
    }
  };

  for (const evt of events) {
    target.addEventListener(evt, onGesture, { capture: true, passive: true });
  }

  return cleanup;
}

export function playCueTone(cue, prefs = DEFAULT_SOUND_PREFS, opts = {}) {
  const presetName = ALLOWED_PRESETS.has(prefs.sound_preset)
    ? prefs.sound_preset
    : DEFAULT_SOUND_PREFS.sound_preset;
  const preset = SOUND_PRESETS[presetName];
  const notes = preset?.[cue];
  if (!Array.isArray(notes) || notes.length === 0) return false;

  const volume = Number.isFinite(prefs.sound_volume)
    ? Math.max(0, Math.min(100, prefs.sound_volume))
    : DEFAULT_SOUND_PREFS.sound_volume;
  if (volume <= 0) return false;

  const ctx = opts.audioContext || getAudioContext(opts.AudioContextCtor || null);
  if (!ctx) return false;

  if (ctx.state === "suspended" && typeof ctx.resume === "function") {
    try {
      const p = ctx.resume();
      if (p && typeof p.catch === "function") p.catch(() => {});
    } catch {
      return false;
    }
  }

  const startBase = (typeof ctx.currentTime === "number" ? ctx.currentTime : 0) + 0.01;
  const masterGain = (volume / 100) * MAX_GAIN;

  for (const note of notes) {
    const osc = ctx.createOscillator();
    const gain = ctx.createGain();
    const t0 = startBase + note.offset;
    const attack = Math.min(0.012, note.duration * 0.2);
    const tEnd = t0 + note.duration;
    const peak = Math.max(0.001, masterGain * note.gain);

    osc.type = note.type || "sine";
    osc.frequency.setValueAtTime(note.freq, t0);

    gain.gain.setValueAtTime(0.0001, t0);
    gain.gain.linearRampToValueAtTime(peak, t0 + attack);
    gain.gain.exponentialRampToValueAtTime(0.0001, tEnd);

    osc.connect(gain);
    gain.connect(ctx.destination);

    osc.onended = () => {
      try {
        osc.disconnect();
        gain.disconnect();
      } catch {
        // Ignore already-disconnected nodes.
      }
    };

    osc.start(t0);
    osc.stop(tEnd + 0.02);
  }

  return true;
}

export function selectSoundCue(transitions, prefs, env = {}) {
  if (!prefs?.sound_enabled || prefs.sound_volume <= 0) return null;
  if (!Array.isArray(transitions) || transitions.length === 0) return null;

  const doc = env.doc !== undefined ? env.doc : typeof document !== "undefined" ? document : null;
  const tabBackgrounded =
    doc?.hidden === true || (typeof doc?.hasFocus === "function" && !doc.hasFocus());

  let chosen = null;

  for (const t of transitions) {
    if (!t || (t.cue !== "done" && t.cue !== "attention")) continue;
    if (t.cue === "done" && !prefs.sound_on_done) continue;
    if (t.cue === "attention" && !prefs.sound_on_attention) continue;

    if (prefs.sound_scope === "unfocused") {
      const eligibleByFocus = tabBackgrounded || !t.focused_pane;
      if (!eligibleByFocus) continue;
    }

    // Prioritize attention (blocked/error) over done when multiple transitions arrive together.
    if (!chosen || (t.cue === "attention" && chosen.cue !== "attention")) {
      chosen = {
        cue: t.cue,
        dedupeKey: typeof t.id === "string" && t.id.length > 0 ? t.id : `${t.cue}:${t.block_id || ""}`,
      };
    }
  }

  return chosen;
}

function claimDedupeSlot(dedupeKey, storage, now) {
  let prev = memoryLastPlayed;
  if (storage) {
    try {
      const raw = storage.getItem(LAST_PLAYED_KEY);
      if (raw) {
        const parsed = JSON.parse(raw);
        if (parsed && typeof parsed.at === "number") prev = parsed;
      }
    } catch {
      // Fall back to in-memory dedupe.
    }
  }

  const elapsed = now - (prev.at || 0);
  if (elapsed >= 0) {
    if (prev.key === dedupeKey && elapsed < DEDUPE_WINDOW_MS) return false;
    if (elapsed < BURST_COOLDOWN_MS) return false;
  }

  const next = { key: dedupeKey, at: now };
  memoryLastPlayed = next;
  if (storage) {
    try {
      storage.setItem(LAST_PLAYED_KEY, JSON.stringify(next));
    } catch {
      // Ignore storage quota / privacy mode errors.
    }
  }
  return true;
}

async function ensureAudioRunning(ctx) {
  if (ctx.state !== "running" && typeof ctx.resume === "function") {
    try {
      await ctx.resume();
    } catch {
      return false;
    }
  }
  return ctx.state === "running";
}

/**
 * Resolves to true if this tab played the cue. The cross-tab slot is claimed only
 * once this tab's audio is running, so a tab that cannot play never silences one
 * that can.
 */
export async function handleActivitySoundEvent(payload, opts = {}) {
  const storage = opts.storage !== undefined ? opts.storage : defaultStorage();
  const prefs = opts.prefs || readSoundPrefs(storage);
  const selected = selectSoundCue(payload?.transitions, prefs, { doc: opts.doc });
  if (!selected) return false;

  const audioContext = opts.audioContext || getAudioContext(opts.AudioContextCtor || null);
  if (!audioContext) return false;

  const clock = typeof opts.now === "function" ? opts.now : Date.now;
  const receivedAt = clock();
  if (!(await ensureAudioRunning(audioContext))) return false;

  // An autoplay-blocked resume() can stay pending until a much later user gesture.
  const now = clock();
  if (now - receivedAt > MAX_RESUME_DELAY_MS) return false;
  if (!claimDedupeSlot(selected.dedupeKey, storage, now)) return false;

  return playCueTone(selected.cue, prefs, { ...opts, audioContext });
}

export function playSoundPreview(cue, overrides = {}, opts = {}) {
  const storage = opts.storage !== undefined ? opts.storage : defaultStorage();
  const prefs = { ...readSoundPrefs(storage), ...overrides, sound_enabled: true };
  if (!opts.audioContext && !opts.AudioContextCtor) {
    unlockAudioContext();
  }
  return playCueTone(cue, prefs, opts);
}

export function resetSoundTestState() {
  sharedAudioContext = null;
  memoryLastPlayed = { key: "", at: 0 };
}
