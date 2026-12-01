/**
 * Resampling a recording as it arrives. Run: `npm test -- streamResample`.
 *
 * A take is converted to the voice-note rate while it records, a few hundred samples at a time.
 * The chunks must come out as the same samples the one-shot filter gives for the whole signal:
 * a filter restarted at every chunk clicks at each edge and loses or repeats a sample there.
 */
import { resample, StreamResampler } from "./wav";

function check(cond: boolean, message: string): void {
  if (!cond) throw new Error(`streamResample selftest: ${message}`);
}

/** Speech-band tones plus noise, so every sample differs from its neighbours. */
function signal(samples: number, rate: number): Float32Array {
  const out = new Float32Array(samples);
  let seed = 0x2545f491;
  for (let i = 0; i < samples; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) | 0;
    const noise = (seed >>> 8) / 0x1000000 - 0.5;
    out[i] =
      0.4 * Math.sin((2 * Math.PI * 440 * i) / rate) +
      0.3 * Math.sin((2 * Math.PI * 3100 * i) / rate + 1) +
      0.2 * noise;
  }
  return out;
}

/** Feeds `input` in pieces of the given sizes (cycled) and returns everything that came out. */
function streamed(input: Float32Array, from: number, to: number, sizes: number[]): Float32Array {
  const resampler = new StreamResampler(from, to);
  const parts: Float32Array[] = [];
  let offset = 0;
  for (let turn = 0; offset < input.length; turn++) {
    const size = Math.min(sizes[turn % sizes.length], input.length - offset);
    parts.push(resampler.push(input.subarray(offset, offset + size)));
    offset += size;
  }
  parts.push(resampler.flush());
  let total = 0;
  for (const part of parts) total += part.length;
  const out = new Float32Array(total);
  let at = 0;
  for (const part of parts) {
    out.set(part, at);
    at += part.length;
  }
  return out;
}

function sameSamples(a: Float32Array, b: Float32Array, what: string): void {
  check(a.length === b.length, `${what}: ${a.length} samples streamed, ${b.length} in one go`);
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) throw new Error(`streamResample selftest: ${what}: sample ${i} is ${a[i]}, not ${b[i]}`);
  }
}

const QUANTUM = [128];
const RAGGED = [128, 1, 2048, 777, 0, 3, 4096, 31, 128, 128, 5000];

for (const [from, to] of [
  [48_000, 22_050],
  [44_100, 22_050],
  [96_000, 22_050],
  [16_000, 22_050],
  [48_000, 16_000],
]) {
  const input = signal(Math.round(from * 1.37) + 11, from);
  const whole = resample(input, from, to);
  check(whole.length === Math.floor(input.length / (from / to)), `${from} Hz: the one-shot length`);
  sameSamples(streamed(input, from, to, QUANTUM), whole, `${from}→${to} in worklet quanta`);
  sameSamples(streamed(input, from, to, RAGGED), whole, `${from}→${to} in ragged chunks`);
  sameSamples(streamed(input, from, to, [1]), whole, `${from}→${to} one sample at a time`);
  sameSamples(streamed(input, from, to, [input.length]), whole, `${from}→${to} in one chunk`);
}

// Shorter than the filter: everything comes out at the flush, with the edges the one-shot has.
for (const n of [1, 2, 3, 17, 40, 200]) {
  const input = signal(n, 48_000);
  sameSamples(streamed(input, 48_000, 22_050, [7]), resample(input, 48_000, 22_050), `${n} samples`);
}

// Already at the note's rate: the samples pass through.
const native = signal(5000, 22_050);
sameSamples(streamed(native, 22_050, 22_050, RAGGED), native, "same rate");

const empty = new StreamResampler(48_000, 22_050);
check(empty.flush().length === 0, "nothing in, nothing out");

// What is held between chunks is the filter's reach, not the recording.
const long = new StreamResampler(48_000, 22_050);
const piece = signal(4800, 48_000);
for (let i = 0; i < 200; i++) long.push(piece);
check(long.held < 200, `a long take holds ${long.held} input samples between chunks`);

console.log("streamResample selftest ok");
