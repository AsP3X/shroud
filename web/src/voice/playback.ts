import { claimSound, registerSound } from "./soundFocus";

const RATES = [1, 1.5, 2] as const;

export type VoicePlaybackState = {
  activeId: string | null;
  playing: boolean;
  currentTime: number;
  duration: number;
  rate: number;
  played: ReadonlySet<string>;
};

type Listener = () => void;

const listeners = new Set<Listener>();

let audio: HTMLAudioElement | null = null;
let objectUrl: string | null = null;
let tick: number | null = null;

/** A note to play next: its message id, audio and type. */
export type VoiceNoteAudio = { id: string; data: Uint8Array; mime: string };

/**
 * Asked when a note has played to its end: the note that follows it in the same recording, if
 * its audio is already on this device, or null when playback stops there (docs/voice-takes.md, "Playback"). The
 * player knows no chats; whoever shows one sets this.
 */
type Continuation = (finishedId: string) => Promise<VoiceNoteAudio | null>;

let continuation: Continuation | null = null;
/**
 * Counts what the listener did: play, pause, seek, stop, another note, leaving the tab. A next
 * note still being loaded when any of that happens is not started.
 */
let actions = 0;

export function setVoiceContinuation(next: Continuation | null): () => void {
  continuation = next;
  return () => {
    if (continuation === next) continuation = null;
  };
}

let snapshot: VoicePlaybackState = {
  activeId: null,
  playing: false,
  currentTime: 0,
  duration: 0,
  rate: 1,
  played: new Set(),
};

function emit(): void {
  snapshot = { ...snapshot };
  for (const listener of listeners) listener();
}

function revoke(): void {
  if (objectUrl) {
    URL.revokeObjectURL(objectUrl);
    objectUrl = null;
  }
}

function stopTick(): void {
  if (tick != null) {
    window.clearInterval(tick);
    tick = null;
  }
}

function startTick(): void {
  stopTick();
  tick = window.setInterval(() => {
    if (!audio) return;
    snapshot = {
      ...snapshot,
      currentTime: audio.currentTime,
      duration: Number.isFinite(audio.duration) ? audio.duration : snapshot.duration,
    };
    if (audio.ended) {
      finish();
      return;
    }
    emit();
  }, 33);
}

/** The note reached its end (the `ended` event and the tick both report it; the first one counts). */
function finish(): void {
  const ended = snapshot.playing ? snapshot.activeId : null;
  stopTick();
  if (audio) audio.currentTime = 0;
  snapshot = { ...snapshot, playing: false, currentTime: 0 };
  emit();
  if (ended !== null) void playOn(ended);
}

/**
 * Goes on to the next note of the same recording, if there is one, from its beginning and at
 * the same speed. Only reaching the end leads here: a pause, a stop or a seek never does.
 */
async function playOn(endedId: string): Promise<void> {
  const ask = continuation;
  if (!ask) return;
  const before = actions;
  let next: VoiceNoteAudio | null = null;
  try {
    next = await ask(endedId);
  } catch {
    next = null;
  }
  // Missing, or its audio is not here: it stops. So it does when the listener did something meanwhile.
  if (!next || before !== actions || snapshot.activeId !== endedId || snapshot.playing) return;
  start(next.id, next.data, next.mime, 0, true, true);
}

function bind(el: HTMLAudioElement): void {
  el.addEventListener("ended", finish);
  // A note this browser can't decode never gets `loadedmetadata`.
  el.addEventListener("error", () => {
    if (audio === el) stopVoice();
  });
}

/** An element playing `data`. `reuse` is given the new audio instead of making a new element. */
function makeAudio(data: Uint8Array, mime: string, reuse: HTMLAudioElement | null): HTMLAudioElement {
  revoke();
  const type = mime && mime !== "application/octet-stream" ? mime : "audio/mp4";
  const copy = new Uint8Array(data.byteLength);
  copy.set(data);
  const blob = new Blob([copy], { type });
  objectUrl = URL.createObjectURL(blob);
  if (reuse) {
    reuse.src = objectUrl;
    return reuse;
  }
  const el = new Audio();
  el.preload = "auto";
  el.setAttribute("playsinline", "");
  el.src = objectUrl;
  bind(el);
  return el;
}

/**
 * `carryOn` is the next note of a recording starting by itself. It plays on the element the
 * listener started the first note on: a browser that only lets a tap start sound (Safari) lets
 * that element go on, and may refuse a new one.
 */
function start(
  id: string,
  data: Uint8Array,
  mime: string,
  fraction: number,
  autoplay: boolean,
  carryOn = false,
): void {
  stopTick();
  const kept = carryOn ? audio : null;
  if (kept) {
    kept.pause();
  } else if (audio) {
    audio.pause();
    audio.removeAttribute("src");
    audio.load();
  }
  const el = makeAudio(data, mime, kept);
  audio = el;
  el.playbackRate = snapshot.rate;
  // The note that was playing is done now, not once this one has loaded: its bubble would keep
  // a pause button wired to this element, and keep it for good if this note never loads.
  if (snapshot.activeId !== null && snapshot.activeId !== id) {
    snapshot = { ...snapshot, activeId: null, playing: false, currentTime: 0, duration: 0 };
    emit();
  }
  const src = objectUrl;
  const applyStart = () => {
    // Another note has taken this element, or it was let go, since this one was asked for.
    if (audio !== el || objectUrl !== src) return;
    const duration = Number.isFinite(el.duration) ? el.duration : 0;
    el.currentTime = duration * Math.min(1, Math.max(0, fraction));
    const played = new Set(snapshot.played);
    played.add(id);
    snapshot = {
      ...snapshot,
      activeId: id,
      duration,
      currentTime: el.currentTime,
      played,
      playing: false,
    };
    if (!autoplay) {
      emit();
      return;
    }
    claimSound("voice");
    void el
      .play()
      .then(() => {
        if (audio !== el) return;
        snapshot = { ...snapshot, playing: true };
        startTick();
        emit();
      })
      .catch(() => {
        if (audio !== el) return;
        snapshot = { ...snapshot, playing: false };
        emit();
      });
    emit();
  };
  if (el.readyState >= 1) applyStart();
  else el.addEventListener("loadedmetadata", applyStart, { once: true });
}

export function getVoicePlayback(): VoicePlaybackState {
  return snapshot;
}

export function subscribeVoicePlayback(listener: Listener): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

export function voiceProgress(id: string): number {
  if (snapshot.activeId !== id || snapshot.duration <= 0) return 0;
  return Math.min(1, Math.max(0, snapshot.currentTime / snapshot.duration));
}

export function voiceDisplayTime(id: string, fallbackMs: number): number {
  if (snapshot.activeId !== id) return fallbackMs / 1000;
  return snapshot.currentTime;
}

export function toggleVoice(id: string, data: Uint8Array, mime: string): void {
  actions += 1;
  if (snapshot.activeId === id && audio) {
    if (snapshot.playing) {
      audio.pause();
      stopTick();
      snapshot = { ...snapshot, playing: false, currentTime: audio.currentTime };
      emit();
    } else {
      const el = audio;
      el.playbackRate = snapshot.rate;
      claimSound("voice");
      void el
        .play()
        .then(() => {
          if (audio !== el) return;
          snapshot = { ...snapshot, playing: true };
          startTick();
          emit();
        })
        .catch(() => {
          // Paused again before it started, or the browser refused to play.
          if (audio !== el) return;
          snapshot = { ...snapshot, playing: false };
          emit();
        });
    }
    return;
  }
  start(id, data, mime, 0, true);
}

export function seekVoice(id: string, data: Uint8Array, mime: string, fraction: number): void {
  const clamped = Math.min(1, Math.max(0, fraction));
  actions += 1;
  if (snapshot.activeId !== id || !audio) {
    start(id, data, mime, clamped, false);
    return;
  }
  audio.currentTime = (Number.isFinite(audio.duration) ? audio.duration : 0) * clamped;
  snapshot = { ...snapshot, currentTime: audio.currentTime };
  emit();
}

export function cycleVoiceRate(): void {
  const index = RATES.indexOf(snapshot.rate as (typeof RATES)[number]);
  const next = RATES[(index < 0 ? 0 : index + 1) % RATES.length];
  snapshot = { ...snapshot, rate: next };
  if (audio) audio.playbackRate = next;
  emit();
}

export function stopVoice(): void {
  actions += 1;
  stopTick();
  if (audio) {
    audio.pause();
    audio.removeAttribute("src");
    audio.load();
    audio = null;
  }
  revoke();
  snapshot = { ...snapshot, activeId: null, playing: false, currentTime: 0, duration: 0 };
  emit();
}

export function measureVoiceDuration(data: Uint8Array, mime: string): Promise<number | null> {
  return new Promise((resolve) => {
    const type = mime && mime !== "application/octet-stream" ? mime : "audio/mp4";
    const copy = new Uint8Array(data.byteLength);
    copy.set(data);
    const url = URL.createObjectURL(new Blob([copy], { type }));
    const probe = new Audio();
    let settled = false;
    const done = (value: number | null) => {
      if (settled) return;
      settled = true;
      URL.revokeObjectURL(url);
      resolve(value);
    };
    probe.preload = "metadata";
    const timer = window.setTimeout(() => done(null), 4000);
    probe.addEventListener("loadedmetadata", () => {
      window.clearTimeout(timer);
      done(Number.isFinite(probe.duration) && probe.duration > 0 ? probe.duration : null);
    });
    probe.addEventListener("error", () => {
      window.clearTimeout(timer);
      done(null);
    });
    probe.src = url;
  });
}

registerSound("voice", () => {
  if (snapshot.activeId) stopVoice();
});

if (typeof document !== "undefined") {
  document.addEventListener("visibilitychange", () => {
    // A next note being loaded does not start in a tab the listener has left.
    if (document.hidden) actions += 1;
    if (document.hidden && snapshot.playing && audio) {
      audio.pause();
      stopTick();
      snapshot = { ...snapshot, playing: false, currentTime: audio.currentTime };
      emit();
    }
  });
  window.addEventListener("pagehide", () => stopVoice());
}
