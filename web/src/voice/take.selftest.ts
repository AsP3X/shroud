/**
 * A recording that runs past one voice note (docs/voice-takes.md, "Recording").
 * Run: `npm test -- voice/take`.
 *
 * The notes of a take, laid end to end, must be the recording exactly: no sample lost at a
 * boundary and none there twice, however the microphone's samples happened to be chunked.
 */
import { downloadCap } from "../media/downloadLimits";
import {
  continuesNotice,
  sendableNotes,
  takeRefs,
  TakeWriter,
  VOICE_NOTE_BYTES,
  VOICE_NOTE_RATE,
  VOICE_NOTE_SAMPLES,
  VOICE_NOTE_SECONDS,
  type CapturedNote,
} from "./take";
import { encodeWav, pcmFromWav, resample } from "./wav";

function check(cond: boolean, message: string): void {
  if (!cond) throw new Error(`take selftest: ${message}`);
}

function signal(samples: number, rate: number): Float32Array {
  const out = new Float32Array(samples);
  let seed = 0x1b873593;
  for (let i = 0; i < samples; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) | 0;
    const noise = (seed >>> 8) / 0x1000000 - 0.5;
    out[i] = 0.5 * Math.sin((2 * Math.PI * 523 * i) / rate) + 0.3 * noise;
  }
  // Past full scale on both sides, so the 16-bit clamp is on the path too.
  out[100] = 1.7;
  out[101] = -1.7;
  return out;
}

function record(input: Float32Array, rate: number, noteSamples: number, sizes: number[]): CapturedNote[] {
  const writer = new TakeWriter(rate, noteSamples);
  let offset = 0;
  for (let turn = 0; offset < input.length; turn++) {
    const size = Math.min(sizes[turn % sizes.length], input.length - offset);
    writer.push(input.subarray(offset, offset + size));
    offset += size;
  }
  return writer.finish();
}

/** The 16-bit samples of every note, one after the other, as bytes. */
function endToEnd(notes: CapturedNote[]): Uint8Array {
  let total = 0;
  for (const note of notes) total += note.wav.length - 44;
  const out = new Uint8Array(total);
  let at = 0;
  for (const note of notes) {
    out.set(note.wav.subarray(44), at);
    at += note.wav.length - 44;
  }
  return out;
}

function sameBytes(a: Uint8Array, b: Uint8Array, what: string): void {
  check(a.length === b.length, `${what}: ${a.length / 2} samples in the notes, ${b.length / 2} recorded`);
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) throw new Error(`take selftest: ${what}: sample ${i >> 1} differs`);
  }
}

// ── The contract's numbers ───────────────────────────────────────────────────

check(VOICE_NOTE_SECONDS === 1200, "a note is full at 1 200 seconds");
check(VOICE_NOTE_RATE === 22_050, "notes are 22.05 kHz");
check(VOICE_NOTE_SAMPLES === 26_460_000, "a full note is 1 200 s of samples");
check(VOICE_NOTE_BYTES === 52_920_044, "a full note is its samples at 16 bits and a 44-byte header");
check(VOICE_NOTE_BYTES < downloadCap("voice"), "a full note is under what receivers download");

// ── Nothing lost or repeated at a boundary ───────────────────────────────────

const NOTE = 5000;
const RAGGED = [128, 1, 2048, 777, 0, 3, 4096, 31, 128, 128, 9000];

for (const rate of [48_000, 44_100, 22_050, 16_000]) {
  // 3.37 notes, so there are three boundaries and a short last note.
  const input = signal(Math.round((NOTE * 3.37 * rate) / VOICE_NOTE_RATE), rate);
  const whole = encodeWav(resample(input, rate, VOICE_NOTE_RATE), VOICE_NOTE_RATE).subarray(44);
  for (const [name, sizes] of [
    ["worklet quanta", [128]],
    ["ragged chunks", RAGGED],
    ["one chunk", [input.length]],
  ] as const) {
    const notes = record(input, rate, NOTE, [...sizes]);
    check(notes.length === 4, `${rate} Hz, ${name}: ${notes.length} notes`);
    for (const note of notes.slice(0, -1)) {
      check(note.samples === NOTE, `${rate} Hz, ${name}: a full note has ${note.samples} samples`);
    }
    sameBytes(endToEnd(notes), whole, `${rate} Hz, ${name}`);
    for (const note of notes) {
      const decoded = pcmFromWav(note.wav);
      check(decoded?.sampleRate === VOICE_NOTE_RATE, `${rate} Hz, ${name}: each note is a 22.05 kHz WAV`);
      check(decoded?.samples.length === note.samples, `${rate} Hz, ${name}: its header counts its samples`);
      check(note.wav.length === 44 + note.samples * 2, `${rate} Hz, ${name}: and nothing follows them`);
    }
  }
}

// A take that ends exactly as a note fills has no empty note after it.
const exact = record(signal(NOTE * 2, VOICE_NOTE_RATE), VOICE_NOTE_RATE, NOTE, [128]);
check(exact.length === 2 && exact[1].samples === NOTE, "two full notes and no empty third");

check(record(new Float32Array(0), 48_000, NOTE, [128]).length === 0, "no audio, no note");

// At a note's real length: 20 minutes and a second, given at the note's own rate so the test
// is quick. The first note is exactly full, and the second starts with the very next sample.
{
  const writer = new TakeWriter(VOICE_NOTE_RATE);
  const second = new Float32Array(VOICE_NOTE_RATE);
  for (let s = 0; s <= VOICE_NOTE_SECONDS; s++) {
    // Each second holds its own number, so the second after the boundary is told from the one before.
    second.fill((s % 100) / 200);
    writer.push(second);
    check(writer.note === (s < VOICE_NOTE_SECONDS - 1 ? 1 : 2), `second ${s} is recorded into note ${writer.note}`);
  }
  const [first, rest, ...more] = writer.finish();
  check(more.length === 0, "20 minutes and a second are two notes");
  check(first.samples === VOICE_NOTE_SAMPLES && first.wav.length === VOICE_NOTE_BYTES, "the first is exactly full");
  check(rest.samples === VOICE_NOTE_RATE, "the second holds the one second after it");
  const value = (wav: Uint8Array, sample: number) =>
    new DataView(wav.buffer, wav.byteOffset).getInt16(44 + sample * 2, true);
  check(value(first.wav, VOICE_NOTE_SAMPLES - 1) === Math.trunc((99 / 200) * 0x7fff), "its last sample is second 1199's");
  check(value(rest.wav, 0) === 0 && value(rest.wav, VOICE_NOTE_RATE - 1) === 0, "the next note is second 1200's, whole");
}

// ── Which note is being recorded ─────────────────────────────────────────────

{
  const writer = new TakeWriter(VOICE_NOTE_RATE, NOTE);
  check(writer.note === 1, "a take starts in its first note");
  writer.push(new Float32Array(NOTE - 1));
  check(writer.note === 1, "one sample short of full is still the first note");
  writer.push(new Float32Array(1));
  check(writer.note === 2, "once the first is full, the second is being recorded");
  writer.push(new Float32Array(NOTE * 2 + 5));
  check(writer.note === 4, "one chunk can fill more than one note");
  check(writer.samples === NOTE * 3 + 5, "samples are counted across the whole take");
  check(writer.seconds === (NOTE * 3 + 5) / VOICE_NOTE_RATE, "and so are its seconds");
}

// ── Each note keeps the levels metered while it recorded ─────────────────────

{
  const writer = new TakeWriter(VOICE_NOTE_RATE, NOTE);
  writer.level(0.1);
  writer.push(new Float32Array(NOTE));
  writer.level(0.2);
  writer.level(0.3);
  writer.push(new Float32Array(10));
  const notes = writer.finish();
  check(notes[0].envelope.join() === "0.1", "the first note's levels");
  check(notes[1].envelope.join() === "0.2,0.3", "the second note's levels");
}

// ── A last note under 0.6 s is dropped; the notes before it are kept ─────────

const note = (seconds: number): CapturedNote => ({
  wav: new Uint8Array(44),
  samples: Math.round(seconds * VOICE_NOTE_RATE),
  envelope: [],
});
check(sendableNotes([note(0.59)], 0.6).length === 0, "a mis-tap alone is nothing");
check(sendableNotes([note(0.6)], 0.6).length === 1, "0.6 s is a note");
const full = [note(1200), note(1200), note(0.3)];
check(sendableNotes(full, 0.6).length === 2, "the moment after a full note is dropped, the full notes stay");
check(sendableNotes(full, 0.6)[1] === full[1], "and stay in order");
check(sendableNotes([note(0.2), note(5)], 0.6).length === 2, "only the last note is measured");
check(sendableNotes([], 0.6).length === 0, "nothing recorded, nothing to send");

// ── The take fields (docs/voice-takes.md, "Sending") ─────────────────────────

check(takeRefs(0).length === 0, "no notes, no fields");
check(takeRefs(1).length === 1 && takeRefs(1)[0] === null, "a take of one note carries none");
const refs = takeRefs(3);
check(refs.length === 3, "one per note");
check(refs.every((ref) => ref !== null && ref.id === refs[0]!.id && ref.count === 3), "the same id and count in each");
check(refs.map((ref) => ref!.part).join() === "1,2,3", "places count from 1");
check(/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(refs[0]!.id), "a lower-case UUID");
check(takeRefs(2)[0]!.id !== refs[0]!.id, "every take has its own id");

// ── The line above the recording bar ─────────────────────────────────────────

check(continuesNotice(1) === null, "nothing during the first note");
check(continuesNotice(2) === "Continues as voice message 2", "the second note");
check(continuesNotice(3) === "Continues as voice message 3", "the third");

console.log("take selftest ok");
