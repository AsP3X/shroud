/** Sealed JSON inside a `content_type = media` message (matches iOS `MediaMessagePayload`). */
import { parseLinkPreview, previewOfText, type LinkPreview } from "../links";
import { parseReplyRef, replyRefWire, type ReplyRef } from "../reply";

export type MediaPayload = {
  t: string;
  mime: string;
  w: number;
  h: number;
  k: string;
  c?: string | null;
  d?: number | null;
  wf?: string | null;
  th?: string | null;
  s?: number | null;
  /** The message this one replies to; absent on payloads sealed before replies existed. */
  re?: Record<string, string> | null;
  /**
   * Link preview of a `t: "link"` message: a text message whose preview has a large image,
   * sent as media so the image can be the (encrypted) blob. `c` is the full message text.
   */
  lp?: Record<string, unknown> | null;
  /**
   * File name of a `t: "file"` message (docs/file-sharing.md §1), cleaned by the sender;
   * receivers clean it again before showing or saving it.
   */
  n?: string | null;
  /**
   * Page count of a PDF sent as a file (docs/file-sharing.md §1, §10), when the sender could read
   * it: an integer ≥ 1. Absent on other types and on payloads from before §10.
   */
  pg?: number | null;
  /**
   * Title and artist tags of an audio file sent as a file (docs/file-sharing.md §11.2), cleaned
   * by the sender; receivers clean them again. Its `d` is the duration in ms, its `th` the cover.
   */
  ti?: string | null;
  ar?: string | null;
  /**
   * The recipient's user id, lowercased (my own in Notes): set when sealing, checked on open by
   * `recipientAccepted` (`sealedRecipient.ts`, security audit M7). Absent on payloads from before
   * it; `parseMediaPayload` does not read it.
   */
  to?: string | null;
  /**
   * A voice note that is one of several from one recording (docs/voice-takes.md): the take's id,
   * this note's place in it from 1, and how many notes it has. All three or none; a take of one
   * note carries none. `parseMediaPayload` keeps them only when all three are well-formed.
   */
  tk?: string | null;
  tp?: number | null;
  tn?: number | null;
};

/** Which note of which take a voice note is (`tk`, `tp`, `tn`). */
export type TakeRef = { id: string; part: number; count: number };

/** Longest take id read, and the most notes a take may claim (docs/voice-takes.md). */
const MAX_TAKE_ID_CHARS = 64;
const MAX_TAKE_NOTES = 1000;

/**
 * The take fields as sealed, or null when any of them is missing or malformed: the note is then
 * an ordinary one. They are the sender's word, so nothing is repaired or guessed.
 */
function takeOf(tk: unknown, tp: unknown, tn: unknown): TakeRef | null {
  if (typeof tk !== "string" || tk.length === 0 || tk.length > MAX_TAKE_ID_CHARS) return null;
  if (typeof tn !== "number" || !Number.isInteger(tn) || tn < 2 || tn > MAX_TAKE_NOTES) return null;
  if (typeof tp !== "number" || !Number.isInteger(tp) || tp < 1 || tp > tn) return null;
  return { id: tk, part: tp, count: tn };
}

/** `pg` as sealed, or null when it is missing or not a page count. */
function pageCountOf(raw: unknown): number | null {
  return typeof raw === "number" && Number.isInteger(raw) && raw >= 1 ? raw : null;
}

export function parseMediaPayload(raw: string): MediaPayload | null {
  const trimmed = raw.trim();
  if (!trimmed.startsWith("{")) return null;
  try {
    const parsed = JSON.parse(trimmed) as Partial<MediaPayload>;
    if (typeof parsed.t !== "string" || typeof parsed.k !== "string") return null;
    const take = takeOf(parsed.tk, parsed.tp, parsed.tn);
    return {
      t: parsed.t,
      mime: typeof parsed.mime === "string" ? parsed.mime : "application/octet-stream",
      w: typeof parsed.w === "number" ? parsed.w : 0,
      h: typeof parsed.h === "number" ? parsed.h : 0,
      k: parsed.k,
      // Strings only: the bubbles `.trim()` these, and a number or object there would throw (W1).
      c: typeof parsed.c === "string" ? parsed.c : null,
      d: typeof parsed.d === "number" ? parsed.d : null,
      wf: typeof parsed.wf === "string" ? parsed.wf : null,
      th: typeof parsed.th === "string" ? parsed.th : null,
      s: typeof parsed.s === "number" ? parsed.s : null,
      re: (parsed as { re?: unknown }).re as Record<string, string> | undefined ?? null,
      lp: (parsed as { lp?: unknown }).lp as Record<string, unknown> | undefined ?? null,
      n: typeof parsed.n === "string" ? parsed.n : null,
      pg: pageCountOf((parsed as { pg?: unknown }).pg),
      ti: typeof parsed.ti === "string" ? parsed.ti : null,
      ar: typeof parsed.ar === "string" ? parsed.ar : null,
      tk: take?.id ?? null,
      tp: take?.part ?? null,
      tn: take?.count ?? null,
    };
  } catch {
    return null;
  }
}

/** Raster picture types a received photo or link picture keeps. */
const PICTURE_MIMES = new Set([
  "image/jpeg",
  "image/png",
  "image/gif",
  "image/webp",
  "image/heic",
  "image/heif",
  "image/avif",
  "image/bmp",
  "image/tiff",
]);

/** `audio/…` or `video/…`, with parameters such as `;codecs=opus`, in printable ASCII. */
const PLAYABLE_MIME = /^(audio|video)\/[a-z0-9][a-z0-9.+-]*(;[ -~]*)?$/;

/**
 * The type a received picture's bytes get. The sender writes `mime`, and a blob typed
 * `text/html` or `image/svg+xml` opens as a page on this origin ("Open image in new tab"), so
 * anything but a raster type is drawn as JPEG. Decoders read the real format from the bytes.
 */
export function receivedPictureMime(mime: string): string {
  const type = mime.trim().toLowerCase();
  return PICTURE_MIMES.has(type) ? type : "image/jpeg";
}

/**
 * The type a received voice note or video gets: the sender's `audio/…` or `video/…` type as
 * sent, else `fallback`. Nothing else, and no control characters: a Blob turns such a type into
 * "", and a tab opened on an untyped blob sniffs it, as HTML too.
 */
export function receivedPlayableMime(mime: string, kind: "audio" | "video", fallback: string): string {
  const type = mime.trim().toLowerCase();
  return PLAYABLE_MIME.test(type) && type.startsWith(`${kind}/`) ? type : fallback;
}

/**
 * A shared file, whatever its `mime` says. Checked before the MIME sniffing below: a PDF, an
 * `audio/` or `video/` file sent as a file must never read as a voice note or a clip.
 */
export function isFilePayload(payload: MediaPayload): boolean {
  return payload.t === "file";
}

export function isVoicePayload(payload: MediaPayload): boolean {
  if (payload.t === "voice") return true;
  if (payload.t === "image" || payload.t === "video" || payload.t === "link" || payload.t === "file") return false;
  return payload.mime.startsWith("audio/");
}

export function isVideoPayload(payload: MediaPayload): boolean {
  if (payload.t === "video") return true;
  if (payload.t === "image" || payload.t === "voice" || payload.t === "link" || payload.t === "file") return false;
  return payload.mime.startsWith("video/");
}

/** The preview of a `t: "link"` payload; null for photos, videos, voice notes and files. */
export function payloadLinkPreview(payload: MediaPayload): LinkPreview | null {
  return payload.t === "link" ? previewOfText(parseLinkPreview(payload.lp), payload.c ?? "") : null;
}

/**
 * Largest transcript sealed or accepted, in UTF-8 bytes (matches iOS
 * `MessageAnnotation.maxTranscriptBytes`). v3 seals DR + peer + self, so a
 * 16 KB transcript is too big for the 64 KB server cap; senders drop `c` from
 * the media payload when the envelope would overflow.
 */
export const MAX_TRANSCRIPT_BYTES = 16 * 1024;

/** Server cap is 64 KiB decoded. v3 carries DR + peer box + self box. */
export const MAX_SEALED_ENVELOPE_BYTES = 60 * 1024;
/** Plaintext budget before sealing; thumbs and long transcripts are the usual offenders. */
export const MAX_MEDIA_PAYLOAD_PLAINTEXT_BYTES = 12 * 1024;

/** Trims to `MAX_TRANSCRIPT_BYTES` at a code-point boundary, marking the cut with "…". */
export function clampTranscript(text: string): string {
  const trimmed = text.trim();
  if (new TextEncoder().encode(trimmed).length <= MAX_TRANSCRIPT_BYTES) return trimmed;
  const budget = MAX_TRANSCRIPT_BYTES - 3; // "…" is three bytes
  let used = 0;
  let kept = "";
  for (const char of trimmed) {
    const code = char.codePointAt(0) ?? 0;
    const size = code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;
    if (used + size > budget) break;
    used += size;
    kept += char;
  }
  return `${kept.trimEnd()}…`;
}

export function encodeWaveform(buckets: number[]): string | null {
  if (!buckets.length) return null;
  let bin = "";
  for (const b of buckets) bin += String.fromCharCode(Math.max(0, Math.min(255, b | 0)));
  return btoa(bin);
}

/** Averages a 0…1 envelope into `buckets` bytes of 0…255 (matches iOS VoiceWaveform.downsample). */
export function downsampleEnvelope(envelope: number[], buckets: number): number[] {
  if (buckets <= 0 || envelope.length === 0) return [];
  const out: number[] = [];
  const stride = envelope.length / buckets;
  for (let bucket = 0; bucket < buckets; bucket++) {
    const start = Math.floor(bucket * stride);
    const end = Math.max(start + 1, Math.floor((bucket + 1) * stride));
    const from = Math.min(start, envelope.length - 1);
    const to = Math.min(end, envelope.length);
    let sum = 0;
    for (let i = from; i < to; i++) sum += envelope[i];
    const mean = to > from ? sum / (to - from) : 0;
    out.push(Math.max(8, Math.min(255, Math.round(mean * 255))));
  }
  return out;
}

export function decodeWaveform(base64: string | null | undefined): number[] | null {
  if (!base64) return null;
  try {
    const bin = atob(base64.trim());
    if (!bin) return null;
    const out = new Array<number>(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  } catch {
    return null;
  }
}

export function waveformUsable(buckets: number[] | null | undefined): boolean {
  if (!buckets || buckets.length === 0) return false;
  let low = 255;
  let high = 0;
  for (const b of buckets) {
    if (b < low) low = b;
    if (b > high) high = b;
  }
  return high - low >= 8;
}

export function normalizeWaveform(buckets: number[]): number[] {
  return buckets.map((b) => Math.min(1, Math.max(0, b / 255)));
}

export function resampleWaveform(samples: number[], count: number): number[] {
  if (count <= 0) return [];
  if (samples.length === count) return samples;
  if (samples.length === 0) return Array.from({ length: count }, () => 0.1);
  return Array.from({ length: count }, (_, index) => {
    const start = Math.floor((index * samples.length) / count);
    const end = Math.max(start + 1, Math.floor(((index + 1) * samples.length) / count));
    const from = Math.min(start, samples.length - 1);
    const to = Math.min(end, samples.length);
    if (to <= from) return samples[from];
    let sum = 0;
    for (let i = from; i < to; i++) sum += samples[i];
    return sum / (to - from);
  });
}

/** Stable stand-in for messages sealed before waveforms existed, or with a flat envelope. */
export function placeholderWaveform(id: string, count: number): number[] {
  let hash = 0x811c9dc5;
  for (let i = 0; i < id.length; i++) {
    hash ^= id.charCodeAt(i);
    hash = Math.imul(hash, 0x01000193);
  }
  return Array.from({ length: count }, (_, index) => {
    const position = index / Math.max(count - 1, 1);
    const envelope = Math.sin(position * Math.PI) * 0.45 + 0.55;
    hash = Math.imul(hash ^ (hash >>> 16), 0x7feb352d);
    hash = Math.imul(hash ^ (hash >>> 15), 0x846ca68b);
    const jitter = ((hash >>> 0) % 1000) / 1000;
    return Math.min(1, Math.max(0.12, envelope * (0.45 + jitter * 0.55)));
  });
}

export function formatVoiceTime(seconds: number): string {
  const total = Math.max(0, Math.round(seconds));
  const minutes = Math.floor(total / 60);
  const rest = total % 60;
  return `${minutes}:${rest.toString().padStart(2, "0")}`;
}

/** `0:07,32` — centiseconds so the recording timer visibly runs. */
export function formatRecordingTime(seconds: number): string {
  const total = Math.max(0, seconds);
  const minutes = Math.floor(total / 60);
  const secs = Math.floor(total) % 60;
  const centis = Math.floor((total - Math.floor(total)) * 100);
  return `${minutes}:${secs.toString().padStart(2, "0")},${centis.toString().padStart(2, "0")}`;
}

/** The quote sealed with a media message, if it is one. */
export function payloadReply(payload: MediaPayload): ReplyRef | null {
  return parseReplyRef(payload.re);
}

/** Adds the quote to a media payload about to be sealed (no-op without one). */
export function withReply<T extends MediaPayload>(payload: T, replyTo: ReplyRef | null | undefined): T {
  if (!replyTo) return payload;
  return { ...payload, re: replyRefWire(replyTo) };
}

/** Which note of which take a parsed voice payload is; null for an ordinary note. */
export function payloadTake(payload: MediaPayload): TakeRef | null {
  return takeOf(payload.tk, payload.tp, payload.tn);
}

/** Adds the take fields to a voice payload about to be sealed (no-op for a take of one note). */
export function withTake<T extends MediaPayload>(payload: T, take: TakeRef | null | undefined): T {
  if (!take) return payload;
  return { ...payload, tk: take.id, tp: take.part, tn: take.count };
}
