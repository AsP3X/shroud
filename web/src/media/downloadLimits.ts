const MIB = 1024 * 1024;

export type DownloadKind = "voice" | "image" | "video";

/**
 * The most sealed bytes each kind of media message may download.
 *
 * A contact chooses which blob a message points at, and the server stores blobs of up to 2 GiB.
 * Voice notes and photos load when their chat opens, without a tap, into this tab's memory, so
 * their ceilings sit well above anything a client sends (hours of voice, a camera original) and
 * far below that. A video downloads on a tap and may be as large as the server stores one.
 *
 * The size a message declares (`s` in its payload) is not used: it is the sender's word, and the
 * clients do not agree on whether it counts the sealed or the plain bytes.
 */
const CEILING: Record<DownloadKind, number> = {
  voice: 64 * MIB,
  image: 128 * MIB,
  video: 2048 * MIB,
};

export function downloadCap(kind: DownloadKind): number {
  return CEILING[kind];
}
