import { downsampleEnvelope, type TakeRef } from "../crypto/mediaPayload";
import { sendableNotes, takeRefs, TakeWriter, VOICE_NOTE_RATE, VOICE_NOTE_SECONDS } from "./take";
import { TRANSCRIBE_MAX_SECONDS, transcribeVoiceWav } from "./transcriber";
import { encodeWav, resample } from "./wav";

export const VOICE_MIN_DURATION = 0.6;
export const VOICE_WAVEFORM_BUCKETS = 44;
export const VOICE_LOCK_PX = 64;
/** One live level per tick (20 Hz, like iOS), so the recording waveform scrolls at a steady pace. */
export const VOICE_METER_MS = 50;

/**
 * One voice note as recorded. A recording (a take) is one of these, or several in order when it
 * ran past `VOICE_NOTE_SECONDS` (docs/voice-takes.md).
 */
export type RecordedNote = {
  data: Uint8Array;
  mime: string;
  durationMs: number;
  waveform: number[];
  /** On-device transcript, sealed into the payload; null when the browser can't transcribe locally. */
  transcript: string | null;
  /**
   * Whisper keeps going even if Send does not wait. AppShell seals this into
   * the payload when it lands in time, or shares it as an annotation after.
   */
  pendingTranscript?: Promise<string | null>;
  /** Which note of the take this is; null when the take is this one note. */
  take: TakeRef | null;
};

type Listener = () => void;

export type RecState = {
  recording: boolean;
  elapsed: number;
  liveLevels: number[];
  /** Levels metered so far this take; keys the live bars so they keep their identity while scrolling. */
  levelCount: number;
  /** The note being recorded, from 1; past 1 the take has run on into a further note. */
  note: number;
};

const TARGET_RATE = VOICE_NOTE_RATE;
/** Enough history to fill the widest recording strip. */
const LIVE_WINDOW = 512;

const listeners = new Set<Listener>();

const IDLE: RecState = { recording: false, elapsed: 0, liveLevels: [], levelCount: 0, note: 1 };

let snapshot: RecState = IDLE;
let stream: MediaStream | null = null;
let ctx: AudioContext | null = null;
let processor: ScriptProcessorNode | null = null;
let worklet: AudioWorkletNode | null = null;
let analyser: AnalyserNode | null = null;
let recorderMime = "";
/**
 * The take as it will be sent: the microphone's samples, converted and cut into notes as they
 * arrive (`TakeWriter`). Null until a take starts.
 */
let writer: TakeWriter | null = null;
/**
 * The same take from a MediaRecorder, used only when no samples arrived at all. `fallback` is
 * the note it is recording, `fallbackDone` the full ones before it.
 */
let fallback: FallbackNote | null = null;
let fallbackDone: FallbackNote[] = [];
/** Samples have arrived in this take, so it is built from them and not from the MediaRecorder. */
let pcmArrived = false;
let startedAt = 0;
let meterTimer: number | null = null;
let sessionId = 0;
/* Sum of squares and sample count since the last tick. The worklet delivers
   128-frame quanta (~375/s); metering each one made the live bars flicker and
   re-rendered every subscriber hundreds of times a second. */
let meterSum = 0;
let meterCount = 0;
let meterPeak = 0;

function emit(): void {
  snapshot = { ...snapshot };
  for (const fn of listeners) fn();
}

/**
 * Same mapping as iOS `VoiceRecorder.normalize`: a -50 dB floor, average and peak
 * blended 70/30, then a gentle curve. Web notes then draw the same bars as notes
 * from iPhone instead of a flatter, quieter envelope.
 */
function levelFromPower(rms: number, peak: number): number {
  const scaled = (amplitude: number) =>
    amplitude > 0 ? Math.max(0, Math.min(1, (20 * Math.log10(amplitude) + 50) / 50)) : 0;
  return Math.min(1, Math.pow(scaled(rms) * 0.7 + scaled(peak) * 0.3, 0.6));
}

function pushPcm(channel: Float32Array): void {
  if (!snapshot.recording || !writer) return;
  if (!pcmArrived && channel.length > 0) {
    pcmArrived = true;
    dropFallbackAudio();
  }
  // Converted and cut into notes here, on counted samples: the boundary does not wait for a timer.
  writer.push(channel);
  let sum = 0;
  let peak = meterPeak;
  for (let i = 0; i < channel.length; i++) {
    const sample = channel[i];
    sum += sample * sample;
    if (Math.abs(sample) > peak) peak = Math.abs(sample);
  }
  meterSum += sum;
  meterCount += channel.length;
  meterPeak = peak;
  if (writer.note !== snapshot.note) {
    snapshot = { ...snapshot, note: writer.note };
    for (const fn of listeners) fn();
  }
}

function analyserLevel(): number {
  if (!analyser) return 0;
  const buf = new Uint8Array(new ArrayBuffer(analyser.fftSize));
  analyser.getByteTimeDomainData(buf);
  let sum = 0;
  let peak = 0;
  for (let i = 0; i < buf.length; i++) {
    const n = (buf[i] - 128) / 128;
    sum += n * n;
    if (Math.abs(n) > peak) peak = Math.abs(n);
  }
  return levelFromPower(Math.sqrt(sum / Math.max(1, buf.length)), peak);
}

function tick(): void {
  if (!startedAt) return;
  rollFallbackIfFull();
  if (ctx?.state === "suspended") void ctx.resume();
  const level =
    meterCount > 0 ? levelFromPower(Math.sqrt(meterSum / meterCount), meterPeak) : analyserLevel();
  meterSum = 0;
  meterCount = 0;
  meterPeak = 0;
  writer?.level(level);
  if (fallback && !fallback.dropped) fallback.envelope.push(level);
  const live =
    snapshot.liveLevels.length >= LIVE_WINDOW
      ? snapshot.liveLevels.slice(snapshot.liveLevels.length - LIVE_WINDOW + 1)
      : snapshot.liveLevels.slice();
  live.push(level);
  snapshot = {
    recording: true,
    elapsed: (performance.now() - startedAt) / 1000,
    liveLevels: live,
    levelCount: snapshot.levelCount + 1,
    note: recordingNote(),
  };
  for (const fn of listeners) fn();
}

/** The note being recorded: counted in samples, or in recorders when no samples arrive. */
function recordingNote(): number {
  return writer && pcmArrived ? writer.note : fallbackDone.length + 1;
}

function pickRecorderMime(): string | null {
  if (typeof MediaRecorder === "undefined") return null;
  for (const type of ["audio/mp4", "audio/aac", "audio/webm;codecs=opus", "audio/webm"]) {
    if (MediaRecorder.isTypeSupported(type)) return type;
  }
  return null;
}

function teardownGraph(stopRecorder = true): void {
  if (meterTimer != null) {
    window.clearInterval(meterTimer);
    meterTimer = null;
  }
  if (processor) {
    processor.onaudioprocess = null;
    try {
      processor.disconnect();
    } catch {
      /* already disconnected */
    }
    processor = null;
  }
  if (worklet) {
    try {
      worklet.port.onmessage = null;
      worklet.disconnect();
    } catch {
      /* already disconnected */
    }
    worklet = null;
  }
  if (analyser) {
    try {
      analyser.disconnect();
    } catch {
      /* already disconnected */
    }
    analyser = null;
  }
  if (stopRecorder) {
    for (const note of [...fallbackDone, ...(fallback ? [fallback] : [])]) {
      if (note.rec.state === "inactive") continue;
      try {
        note.rec.stop();
      } catch {
        /* ignore */
      }
    }
  }
  fallback = null;
  fallbackDone = [];
  if (ctx) {
    void ctx.close();
    ctx = null;
  }
  stream?.getTracks().forEach((t) => t.stop());
  stream = null;
}

async function attachCapture(context: AudioContext, source: MediaStreamAudioSourceNode): Promise<void> {
  /* MediaStreamDestination keeps the graph alive without a muted GainNode
     (Chrome skips processing when gain is 0, which killed both the meter and PCM). */
  const sink = context.createMediaStreamDestination();
  analyser = context.createAnalyser();
  analyser.fftSize = 2048;
  source.connect(analyser);
  analyser.connect(sink);

  try {
    await context.audioWorklet.addModule("/voice-capture-worklet.js");
    const node = new AudioWorkletNode(context, "shroud-capture", {
      numberOfInputs: 1,
      numberOfOutputs: 1,
      channelCount: 1,
    });
    worklet = node;
    node.port.onmessage = (event) => {
      const data = event.data;
      if (data instanceof Float32Array) pushPcm(data);
      else if (data instanceof ArrayBuffer) pushPcm(new Float32Array(data));
    };
    source.connect(node);
    node.connect(sink);
  } catch {
    const proc = context.createScriptProcessor(2048, 1, 1);
    processor = proc;
    source.connect(proc);
    proc.connect(sink);
    proc.onaudioprocess = (event) => {
      pushPcm(event.inputBuffer.getChannelData(0));
    };
  }
}

async function blobToWav(blob: Blob, _fallbackRate: number): Promise<Uint8Array | null> {
  try {
    const raw = await blob.arrayBuffer();
    const tmp = new AudioContext();
    try {
      const decoded = await tmp.decodeAudioData(raw.slice(0));
      const channel = decoded.getChannelData(0);
      const resampled = resample(channel, decoded.sampleRate, TARGET_RATE);
      return encodeWav(resampled, TARGET_RATE);
    } finally {
      void tmp.close();
    }
  } catch {
    if (blob.size < 64) return null;
    /* Last resort: ship the native container (may not play on iOS). */
    return new Uint8Array(await blob.arrayBuffer());
  }
}

/** One note's worth of a MediaRecorder: its own recorder, so the next can start before it stops. */
type FallbackNote = {
  rec: MediaRecorder;
  chunks: Blob[];
  /** `performance.now()` when it started and, once the next has taken over, when that was. */
  startedAt: number;
  endedAt: number | null;
  envelope: number[];
  /** Set once samples arrive: its audio is not needed and is no longer kept. */
  dropped: boolean;
  /** Resolves when the recorder has stopped and handed over its last data. */
  stopped: Promise<void> | null;
};

function startFallbackNote(media: MediaStream): FallbackNote | null {
  if (typeof MediaRecorder === "undefined") return null;
  const rec = recorderMime ? new MediaRecorder(media, { mimeType: recorderMime }) : new MediaRecorder(media);
  const note: FallbackNote = {
    rec,
    chunks: [],
    startedAt: performance.now(),
    endedAt: null,
    envelope: [],
    dropped: pcmArrived,
    stopped: null,
  };
  rec.ondataavailable = (event) => {
    if (!note.dropped && event.data.size > 0) note.chunks.push(event.data);
    // Data arrives several times a second, also while timers are held back in a background tab.
    if (fallback === note) rollFallbackIfFull();
  };
  try {
    rec.start(100);
  } catch {
    rec.start();
  }
  return note;
}

/** Stops a fallback recorder and waits (not for ever) until it has handed over its last data. */
function stopFallbackNote(note: FallbackNote): Promise<void> {
  if (note.stopped) return note.stopped;
  note.endedAt = note.endedAt ?? performance.now();
  note.stopped = new Promise((resolve) => {
    if (note.rec.state === "inactive") {
      resolve();
      return;
    }
    const timer = window.setTimeout(resolve, 2500);
    note.rec.onstop = () => {
      window.clearTimeout(timer);
      resolve();
    };
    try {
      note.rec.stop();
    } catch {
      window.clearTimeout(timer);
      resolve();
    }
  });
  return note.stopped;
}

/**
 * The fallback's note boundary. With no samples to count, it goes by the clock (read here, so a
 * late timer makes the note a little longer, never loses audio). The next recorder starts on the
 * same stream before this one stops: nothing between them is lost, and the few milliseconds
 * both run are in both notes. The microphone itself is not touched.
 */
function rollFallbackIfFull(): void {
  const current = fallback;
  if (!current || !stream || current.dropped) return;
  if (performance.now() - current.startedAt < VOICE_NOTE_SECONDS * 1000) return;
  let next: FallbackNote | null = null;
  try {
    next = startFallbackNote(stream);
  } catch {
    next = null;
  }
  // No second recorder: this one keeps going, and its note is longer than it should be.
  if (!next) return;
  fallback = next;
  fallbackDone.push(current);
  void stopFallbackNote(current);
  snapshot = { ...snapshot, note: recordingNote() };
  for (const fn of listeners) fn();
}

/** Samples arrive, so the take is built from them; the MediaRecorder's copy is let go. */
function dropFallbackAudio(): void {
  for (const note of [...fallbackDone, ...(fallback ? [fallback] : [])]) {
    note.dropped = true;
    note.chunks.length = 0;
  }
}

export function getVoiceRecorder(): RecState {
  return snapshot;
}

export function subscribeVoiceRecorder(listener: Listener): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

export async function startVoiceRecord(): Promise<boolean> {
  if (snapshot.recording) return true;
  const id = ++sessionId;
  const media = await navigator.mediaDevices.getUserMedia({ audio: true });
  if (id !== sessionId) {
    media.getTracks().forEach((t) => t.stop());
    return false;
  }
  stream = media;
  try {
    const AC =
      window.AudioContext ||
      (window as unknown as { webkitAudioContext: typeof AudioContext }).webkitAudioContext;
    ctx = new AC();
    if (ctx.state === "suspended") await ctx.resume();
    if (id !== sessionId) {
      teardownGraph();
      return false;
    }
    writer = new TakeWriter(ctx.sampleRate);
    pcmArrived = false;
    meterSum = 0;
    meterCount = 0;
    meterPeak = 0;
    startedAt = performance.now();
    snapshot = { recording: true, elapsed: 0, liveLevels: [], levelCount: 0, note: 1 };
    const source = ctx.createMediaStreamSource(stream);
    await attachCapture(ctx, source);
    if (id !== sessionId) {
      teardownGraph();
      return false;
    }

    recorderMime = pickRecorderMime() ?? "";
    fallbackDone = [];
    fallback = startFallbackNote(media);

    meterTimer = window.setInterval(tick, VOICE_METER_MS);
    emit();
    return true;
  } catch (err) {
    media.getTracks().forEach((t) => t.stop());
    if (id === sessionId) {
      teardownGraph();
      snapshot = IDLE;
      emit();
    }
    throw err;
  }
}

export function cancelVoiceRecord(): void {
  sessionId += 1;
  teardownGraph();
  // Every note of the take goes, the full ones included.
  writer = null;
  startedAt = 0;
  snapshot = IDLE;
  emit();
}

const interruptListeners = new Set<Listener>();

/** The composer folds its strip away when something else takes the microphone. */
export function onVoiceInterrupt(listener: Listener): () => void {
  interruptListeners.add(listener);
  return () => {
    interruptListeners.delete(listener);
  };
}

/** A call takes the microphone: a take in progress (or starting) is discarded. */
export function interruptVoiceRecord(): void {
  for (const fn of [...interruptListeners]) fn();
  cancelVoiceRecord();
}

/**
 * Ends the take and returns its notes in order: one, or several when it ran past
 * `VOICE_NOTE_SECONDS`. Empty when it was too short to be a note.
 */
export async function finishVoiceRecord(opts?: { conversationId?: string }): Promise<RecordedNote[]> {
  /* Timers are throttled in background tabs, so the last tick can be stale. */
  const wallSeconds = startedAt ? (performance.now() - startedAt) / 1000 : snapshot.elapsed;
  if (meterTimer != null) {
    window.clearInterval(meterTimer);
    meterTimer = null;
  }
  // The take ends here: what the microphone delivers while the recorders stop is not part of it.
  const captured = writer ? writer.finish() : [];
  writer = null;
  const recorded = [...fallbackDone, ...(fallback ? [fallback] : [])];
  const mime = recorderMime;

  await Promise.all(recorded.map(stopFallbackNote));

  teardownGraph(false);
  startedAt = 0;
  snapshot = IDLE;
  emit();

  if (captured.length > 0) {
    const notes = sendableNotes(captured, VOICE_MIN_DURATION);
    const refs = takeRefs(notes.length);
    return notes.map((note, index) => ({
      data: note.wav,
      mime: "audio/wav",
      durationMs: Math.max(1, Math.round((note.samples / TARGET_RATE) * 1000)),
      waveform: downsampleEnvelope(note.envelope, VOICE_WAVEFORM_BUCKETS),
      transcript: null,
      pendingTranscript: transcribeNote(note.wav, note.samples / TARGET_RATE, opts?.conversationId),
      take: refs[index],
    }));
  }

  // No samples at all: the MediaRecorder's notes, each decoded to the same WAV.
  if (wallSeconds < VOICE_MIN_DURATION) return [];
  const timed = recorded.map((note) => ({
    note,
    samples: Math.round((((note.endedAt ?? performance.now()) - note.startedAt) / 1000) * TARGET_RATE),
  }));
  const notes: Omit<RecordedNote, "take">[] = [];
  for (const { note, samples } of sendableNotes(timed, VOICE_MIN_DURATION)) {
    const blob = note.chunks.length ? new Blob(note.chunks, { type: mime || note.rec.mimeType }) : null;
    if (!blob || blob.size <= 64) continue;
    const wav = await blobToWav(blob, TARGET_RATE);
    if (!wav || wav.length <= 44) continue;
    const looksWav = wav[0] === 0x52 && wav[1] === 0x49;
    const seconds = samples / TARGET_RATE;
    notes.push({
      data: wav,
      mime: looksWav ? "audio/wav" : mime || blob.type || "audio/webm",
      durationMs: Math.max(1, Math.round(seconds * 1000)),
      waveform: downsampleEnvelope(note.envelope, VOICE_WAVEFORM_BUCKETS),
      transcript: null,
      pendingTranscript: looksWav ? transcribeNote(wav, seconds, opts?.conversationId) : undefined,
    });
  }
  if (notes.length === 0) throw new Error("empty recording");
  const refs = takeRefs(notes.length);
  return notes.map((note, index) => ({ ...note, take: refs[index] }));
}

/**
 * On-device transcript of one note, from the WAV that is sent. Notes longer than
 * `TRANSCRIBE_MAX_SECONDS` go without one from this device.
 */
function transcribeNote(
  wav: Uint8Array,
  seconds: number,
  conversationId?: string,
): Promise<string | null> | undefined {
  if (seconds > TRANSCRIBE_MAX_SECONDS) return undefined;
  return transcribeVoiceWav(wav, { conversationId });
}
