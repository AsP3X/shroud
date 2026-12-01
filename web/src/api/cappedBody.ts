/** Bytes moved so far, and the expected total when the server (or caller) knows it. */
export type TransferProgress = (loaded: number, total: number | null) => void;

/** A response body larger than its caller allows. Nothing of it is returned. */
export class BodyTooLargeError extends Error {
  readonly maxBytes: number;
  constructor(maxBytes: number) {
    super("This download is larger than its message allows.");
    this.name = "BodyTooLargeError";
    this.maxBytes = maxBytes;
  }
}

export interface ReadBodyOptions {
  /** The most bytes the body may have. Unset reads whatever comes. */
  maxBytes?: number;
  onProgress?: TransferProgress;
  /** The total to report when the server sends no `Content-Length`. */
  expectedBytes?: number;
  signal?: AbortSignal;
}

/**
 * Reads a response body, stopping at `maxBytes`.
 *
 * A contact chooses which blob a media message points at, and the server stores blobs of up to
 * 2 GiB. Without a cap, opening a chat could pull gigabytes into this tab's memory for a "voice
 * note" (security audit). A declared length over the cap is refused before a byte is read; a
 * body that turns out longer is cancelled as soon as it passes the cap.
 */
export async function readBody(res: Response, options: ReadBodyOptions = {}): Promise<Uint8Array> {
  const { maxBytes, onProgress, expectedBytes, signal } = options;
  const declared = Number(res.headers.get("Content-Length"));
  if (maxBytes !== undefined && declared > maxBytes) {
    await res.body?.cancel();
    throw new BodyTooLargeError(maxBytes);
  }
  if (!res.body || (maxBytes === undefined && !onProgress)) {
    const whole = new Uint8Array(await res.arrayBuffer());
    if (maxBytes !== undefined && whole.byteLength > maxBytes) throw new BodyTooLargeError(maxBytes);
    return whole;
  }
  // Read in chunks: a photo can show how far along it is, and a body over the cap stops early.
  const total = declared > 0 ? declared : (expectedBytes ?? null);
  const reader = res.body.getReader();
  const chunks: Uint8Array[] = [];
  let loaded = 0;
  onProgress?.(0, total);
  for (;;) {
    if (signal?.aborted) {
      await reader.cancel();
      throw signal.reason ?? new DOMException("Aborted", "AbortError");
    }
    const { done, value } = await reader.read();
    if (done) break;
    loaded += value.byteLength;
    if (maxBytes !== undefined && loaded > maxBytes) {
      await reader.cancel();
      throw new BodyTooLargeError(maxBytes);
    }
    chunks.push(value);
    onProgress?.(loaded, total);
  }
  const out = new Uint8Array(loaded);
  let offset = 0;
  for (const chunk of chunks) {
    out.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return out;
}
