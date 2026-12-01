/** 16-bit mono PCM WAV. iOS AVAudioPlayer and HTMLAudioElement both play this. */

/** Sinc zero crossings on each side of an output sample. */
const ZERO_CROSSINGS = 16;
/** Cutoff as a share of the lower Nyquist rate, so the filter has stopped before it. */
const CUTOFF = 0.9;
/** Kernel table steps per zero crossing; read with linear interpolation. */
const TABLE_STEPS = 128;

/** Blackman-windowed sinc over [0, ZERO_CROSSINGS], one entry per step and one spare. */
const KERNEL = (() => {
  const table = new Float32Array(ZERO_CROSSINGS * TABLE_STEPS + 2);
  for (let i = 0; i <= ZERO_CROSSINGS * TABLE_STEPS; i++) {
    const x = i / TABLE_STEPS;
    const sinc = i === 0 ? 1 : Math.sin(Math.PI * x) / (Math.PI * x);
    const u = x / ZERO_CROSSINGS;
    table[i] = sinc * (0.42 + 0.5 * Math.cos(Math.PI * u) + 0.08 * Math.cos(2 * Math.PI * u));
  }
  return table;
})();

/** Kernel units per input sample: below one when downsampling, which widens the kernel and
    lowers its cutoff to the output's Nyquist rate. */
function kernelScale(fromRate: number, toRate: number): number {
  return Math.min(1, toRate / fromRate) * CUTOFF;
}

/**
 * One output sample: the input samples `from`…`to` around `center`, weighted by the kernel and
 * divided by the weight sum. Positions count from the start of the signal; `window[0]` is the
 * sample at `base`, so the same sum is taken whether the whole signal or only its recent end is
 * at hand.
 */
function filtered(
  window: Float32Array,
  base: number,
  center: number,
  from: number,
  to: number,
  scale: number,
): number {
  let acc = 0;
  let weights = 0;
  for (let k = from; k <= to; k++) {
    const at = Math.abs(k - center) * scale * TABLE_STEPS;
    const j = Math.floor(at);
    const weight = KERNEL[j] + (KERNEL[j + 1] - KERNEL[j]) * (at - j);
    acc += window[k - base] * weight;
    weights += weight;
  }
  return weights !== 0 ? acc / weights : 0;
}

/**
 * Band-limited resampling with a windowed-sinc filter. Plain interpolation from
 * 48 kHz to 16 kHz folds everything above 8 kHz (the hiss of s, sh, f) back into
 * the band Whisper hears; this filter removes it first (80 dB down). Each output is
 * divided by its weight sum, so the edges keep their level. Android runs the same
 * filter (`AudioPcmDecoder.resample`); iOS converts with AVAudioConverter.
 */
export function resample(input: Float32Array, fromRate: number, toRate: number): Float32Array {
  if (fromRate === toRate || input.length === 0) return input;
  const step = fromRate / toRate;
  const outLen = Math.max(1, Math.floor(input.length / step));
  const out = new Float32Array(outLen);
  const scale = kernelScale(fromRate, toRate);
  const reach = ZERO_CROSSINGS / scale;
  const last = input.length - 1;
  for (let i = 0; i < outLen; i++) {
    // Upsampling ends up to one input sample past the last one; hold it there.
    const center = Math.min(i * step, last);
    const from = Math.max(0, Math.ceil(center - reach));
    const to = Math.min(last, Math.floor(center + reach));
    out[i] = filtered(input, 0, center, from, to, scale);
  }
  return out;
}

/**
 * `resample` for a signal that arrives in pieces, as a recording does. The outputs of every
 * `push` and of the final `flush`, laid end to end, are the samples `resample` gives for the
 * whole signal, bit for bit: an output is written only once every input sample its kernel
 * reaches has arrived, and the input it may still need is kept until then. So a chunk edge is
 * not an edge of the filter, and no sample is lost or made twice there. Between chunks it holds
 * the kernel's reach (about 80 samples from 48 kHz), not the recording.
 */
export class StreamResampler {
  private readonly same: boolean;
  private readonly step: number;
  private readonly scale: number;
  private readonly reach: number;
  /** Input not yet out of every later kernel's reach; `window[0]` is input sample `base`. */
  private window: Float32Array<ArrayBufferLike> = new Float32Array(0);
  private base = 0;
  /** Input samples received, and output samples written. */
  private received = 0;
  private written = 0;

  constructor(fromRate: number, toRate: number) {
    this.same = fromRate === toRate;
    this.step = fromRate / toRate;
    this.scale = kernelScale(fromRate, toRate);
    this.reach = ZERO_CROSSINGS / this.scale;
  }

  /** Input samples kept for the outputs still to come. */
  get held(): number {
    return this.window.length;
  }

  /** Takes the next input samples and returns the outputs they complete (a copy at the same rate). */
  push(chunk: Float32Array): Float32Array {
    if (this.same) return new Float32Array(chunk);
    if (chunk.length === 0) return new Float32Array(0);
    const joined = new Float32Array(this.window.length + chunk.length);
    joined.set(this.window);
    joined.set(chunk, this.window.length);
    this.window = joined;
    this.received += chunk.length;

    const { step, scale, reach } = this;
    const lastReceived = this.received - 1;
    const out = new Float32Array(Math.ceil(chunk.length / step) + 1);
    let n = 0;
    for (;;) {
      const center = this.written * step;
      const to = Math.floor(center + reach);
      // Its kernel reaches input that is still to come (or, at the end, never does: `flush`).
      if (to > lastReceived) break;
      const from = Math.max(0, Math.ceil(center - reach));
      out[n++] = filtered(this.window, this.base, center, from, to, scale);
      this.written += 1;
    }
    const keepFrom = Math.max(this.base, Math.ceil(this.written * step - reach));
    if (keepFrom > this.base) {
      this.window = this.window.subarray(keepFrom - this.base);
      this.base = keepFrom;
    }
    return out.subarray(0, n);
  }

  /** The signal has ended: returns the last outputs, whose kernels stop at its final sample. */
  flush(): Float32Array {
    if (this.same || this.received === 0) return new Float32Array(0);
    const { step, scale, reach } = this;
    const last = this.received - 1;
    const outLen = Math.max(1, Math.floor(this.received / step));
    const out = new Float32Array(Math.max(0, outLen - this.written));
    for (let n = 0; n < out.length; n++) {
      const center = Math.min(this.written * step, last);
      const from = Math.max(0, Math.ceil(center - reach));
      const to = Math.min(last, Math.floor(center + reach));
      out[n] = filtered(this.window, this.base, center, from, to, scale);
      this.written += 1;
    }
    this.window = new Float32Array(0);
    return out;
  }
}

export const WAV_HEADER_BYTES = 44;

/** The header of a 16-bit mono PCM WAV holding `samples` samples. */
export function wavHeader(samples: number, sampleRate: number): Uint8Array {
  const header = new Uint8Array(WAV_HEADER_BYTES);
  const view = new DataView(header.buffer);
  writeAscii(view, 0, "RIFF");
  view.setUint32(4, 36 + samples * 2, true);
  writeAscii(view, 8, "WAVE");
  writeAscii(view, 12, "fmt ");
  view.setUint32(16, 16, true);
  view.setUint16(20, 1, true);
  view.setUint16(22, 1, true);
  view.setUint32(24, sampleRate, true);
  view.setUint32(28, sampleRate * 2, true);
  view.setUint16(32, 2, true);
  view.setUint16(34, 16, true);
  writeAscii(view, 36, "data");
  view.setUint32(40, samples * 2, true);
  return header;
}

export function encodeWav(samples: Float32Array, sampleRate: number): Uint8Array {
  const n = samples.length;
  const bytes = new Uint8Array(WAV_HEADER_BYTES + n * 2);
  bytes.set(wavHeader(n, sampleRate));
  const view = new DataView(bytes.buffer);
  let offset = WAV_HEADER_BYTES;
  for (let i = 0; i < n; i++) {
    const s = Math.max(-1, Math.min(1, samples[i]));
    view.setInt16(offset, s < 0 ? s * 0x8000 : s * 0x7fff, true);
    offset += 2;
  }
  return bytes;
}

function writeAscii(view: DataView, offset: number, text: string): void {
  for (let i = 0; i < text.length; i++) view.setUint8(offset + i, text.charCodeAt(i));
}

function readAscii(view: DataView, offset: number, n: number): string {
  let text = "";
  for (let i = 0; i < n; i++) text += String.fromCharCode(view.getUint8(offset + i));
  return text;
}

/** 16-bit mono PCM only — what `encodeWav` writes. */
export function pcmFromWav(bytes: Uint8Array): { samples: Float32Array; sampleRate: number } | null {
  if (bytes.length < 44) return null;
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  if (readAscii(view, 0, 4) !== "RIFF" || readAscii(view, 8, 4) !== "WAVE") return null;
  let offset = 12;
  let sampleRate = 0;
  let bits = 0;
  let channels = 0;
  let dataOff = -1;
  let dataLen = 0;
  while (offset + 8 <= bytes.length) {
    const id = readAscii(view, offset, 4);
    const size = view.getUint32(offset + 4, true);
    const start = offset + 8;
    if (id === "fmt ") {
      if (size < 16) return null;
      if (view.getUint16(start, true) !== 1) return null;
      channels = view.getUint16(start + 2, true);
      sampleRate = view.getUint32(start + 4, true);
      bits = view.getUint16(start + 14, true);
    } else if (id === "data") {
      dataOff = start;
      dataLen = size;
      break;
    }
    offset = start + size + (size % 2);
  }
  if (dataOff < 0 || bits !== 16 || channels !== 1 || sampleRate <= 0) return null;
  const n = Math.min(Math.floor(dataLen / 2), Math.floor((bytes.length - dataOff) / 2));
  if (n <= 0) return null;
  const samples = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    const s = view.getInt16(dataOff + i * 2, true);
    samples[i] = s < 0 ? s / 0x8000 : s / 0x7fff;
  }
  return { samples, sampleRate };
}
