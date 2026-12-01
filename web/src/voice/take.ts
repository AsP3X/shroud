/**
 * A recording that runs past one voice note (docs/voice-takes.md): the take carries on in a
 * further note, and its notes are sent one after the other and played as one.
 *
 * Nothing here touches the microphone or the DOM. `recorder.ts` feeds a `TakeWriter` what the
 * microphone delivers; the selftest feeds it a known signal.
 */
import type { TakeRef } from "../crypto/mediaPayload";
import { StreamResampler, wavHeader, WAV_HEADER_BYTES } from "./wav";

/** A note is full at this much audio. The take then continues in the next note. */
export const VOICE_NOTE_SECONDS = 1200;
/** Voice notes are 16-bit mono WAV at this rate: what iOS and every browser play. */
export const VOICE_NOTE_RATE = 22_050;
export const VOICE_NOTE_SAMPLES = VOICE_NOTE_SECONDS * VOICE_NOTE_RATE;
/** A full note as sent, about 53 MB; receivers refuse a voice note over 64 MiB (`media/downloadLimits`). */
export const VOICE_NOTE_BYTES = WAV_HEADER_BYTES + VOICE_NOTE_SAMPLES * 2;

/** One note of a take, as it comes off the microphone. */
export type CapturedNote = {
  /** The note as sent: 16-bit mono WAV at `VOICE_NOTE_RATE`. */
  wav: Uint8Array;
  samples: number;
  /** The levels metered while this note recorded, 0…1. */
  envelope: number[];
};

/** Samples are written into pieces of this size (about 6 s), so a short note holds little. */
const BLOCK_BYTES = 1 << 18;

/**
 * Turns the microphone's samples into the notes of a take while it records.
 *
 * The whole take runs through one resampler, and its output is cut every `noteSamples`
 * samples. So a boundary is only a place in the stream: the filter does not start again there,
 * and the notes laid end to end are the samples one conversion of the whole recording gives.
 * The cut is made by counting samples, never by a clock; a timer runs late in a background tab.
 *
 * What is held is what will be sent: each sample is stored as its two WAV bytes as it arrives
 * (about 44 KB per second), not as the microphone's 32-bit floats at 48 kHz (192 KB per second).
 */
export class TakeWriter {
  private readonly resampler: StreamResampler;
  private readonly done: CapturedNote[] = [];
  private blocks: Uint8Array[] = [];
  /** Samples and metered levels of the note being recorded. */
  private inNote = 0;
  private envelope: number[] = [];
  private total = 0;

  constructor(
    inputRate: number,
    private readonly noteSamples: number = VOICE_NOTE_SAMPLES,
  ) {
    this.resampler = new StreamResampler(inputRate, VOICE_NOTE_RATE);
  }

  /** The note being recorded, from 1: the one the next sample goes into. */
  get note(): number {
    return this.done.length + 1;
  }

  /** Samples written so far in the whole take, at `VOICE_NOTE_RATE`. */
  get samples(): number {
    return this.total;
  }

  get seconds(): number {
    return this.total / VOICE_NOTE_RATE;
  }

  /** The next samples from the microphone, at the rate given to the constructor. */
  push(chunk: Float32Array): void {
    this.write(this.resampler.push(chunk));
  }

  /** A level metered just now; it belongs to the note being recorded. */
  level(value: number): void {
    this.envelope.push(value);
  }

  /** The recording has ended: its notes in order. The writer is spent. */
  finish(): CapturedNote[] {
    this.write(this.resampler.flush());
    if (this.inNote > 0) this.closeNote();
    return this.done.splice(0);
  }

  private write(samples: Float32Array): void {
    for (let i = 0; i < samples.length; i++) {
      const at = (this.inNote * 2) % BLOCK_BYTES;
      if (at === 0) this.blocks.push(new Uint8Array(BLOCK_BYTES));
      const block = this.blocks[this.blocks.length - 1];
      // The same rounding as `encodeWav`: clamped, and scaled by the side it is on.
      const s = Math.max(-1, Math.min(1, samples[i]));
      const value = (s < 0 ? s * 0x8000 : s * 0x7fff) | 0;
      block[at] = value & 0xff;
      block[at + 1] = (value >> 8) & 0xff;
      this.inNote += 1;
      this.total += 1;
      if (this.inNote === this.noteSamples) this.closeNote();
    }
  }

  private closeNote(): void {
    const bytes = this.inNote * 2;
    const wav = new Uint8Array(WAV_HEADER_BYTES + bytes);
    wav.set(wavHeader(this.inNote, VOICE_NOTE_RATE));
    let at = 0;
    // Each piece is let go as it is copied, so a full note is briefly held twice at most.
    for (let b = 0; b < this.blocks.length; b++) {
      const block = this.blocks[b];
      const take = Math.min(block.length, bytes - at);
      wav.set(take === block.length ? block : block.subarray(0, take), WAV_HEADER_BYTES + at);
      at += take;
      this.blocks[b] = EMPTY;
    }
    this.done.push({ wav, samples: this.inNote, envelope: this.envelope });
    this.blocks = [];
    this.inNote = 0;
    this.envelope = [];
  }
}

const EMPTY = new Uint8Array(0);

/**
 * The notes of a finished take that are sent. A last note shorter than `minSeconds` is dropped:
 * alone it is a mis-tap; after full notes it is the moment between a note filling up and the
 * finger lifting, and the notes before it are kept.
 */
export function sendableNotes<T extends { samples: number }>(notes: T[], minSeconds: number): T[] {
  const last = notes[notes.length - 1];
  if (!last) return [];
  return last.samples / VOICE_NOTE_RATE < minSeconds ? notes.slice(0, -1) : notes;
}

/**
 * The take fields for a take of `count` notes, one entry per note in order: the same random id
 * in each, its place from 1, and the count. A take of one note carries none, so an ordinary
 * voice note is unchanged.
 */
export function takeRefs(count: number): (TakeRef | null)[] {
  if (count < 2) return count === 1 ? [null] : [];
  const id = crypto.randomUUID().toLowerCase();
  return Array.from({ length: count }, (_, index) => ({ id, part: index + 1, count }));
}

/** The line above the recording bar: none during the first note, then which note this is. */
export function continuesNotice(note: number): string | null {
  return note >= 2 ? `Continues as voice message ${note}` : null;
}
