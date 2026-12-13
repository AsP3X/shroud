import type { ChatMessage } from "../messaging";

const LEGACY_TODO = /^\[todo:[01]\]/;

/** Removes the 8-character `[todo:0]` / `[todo:1]` marker older to-do notes start with. */
export function stripLegacyTodo(text: string): string {
  return LEGACY_TODO.test(text) ? text.slice(8) : text;
}

/** The note-only `n` object inside a text or media envelope, or null when there is none. */
export function noteData(plaintext: string): Record<string, unknown> | null {
  const trimmed = plaintext.trim();
  if (!trimmed.startsWith("{") || !trimmed.endsWith("}")) return null;
  try {
    const n = (JSON.parse(trimmed) as Record<string, unknown>).n;
    return n !== null && typeof n === "object" && !Array.isArray(n) ? (n as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

/**
 * Decode hook, called once from the decode path for a message of the self conversation with its
 * opened plaintext: the note-only data under `"n"`, if any, is attached as `note`. A message whose
 * plaintext carries none comes back unchanged.
 */
export function withNoteData(msg: ChatMessage, plaintext: string): ChatMessage {
  const n = noteData(plaintext);
  return n ? { ...msg, note: n } : msg;
}

/**
 * Encode hook: the keys a note's envelope carries beyond the ordinary text shape. The Notes send
 * path passes them to the sealer. v1 sends no note data, so it returns null and the wire is
 * unchanged; a feature that stores note data passes it here and it is sealed as `"n"`.
 */
export function envelopeExtras(note: Record<string, unknown> | null = null): Record<string, unknown> | null {
  return note && Object.keys(note).length > 0 ? { n: note } : null;
}

/** A message read from the server's self conversation: legacy to-do text shows as plain text. */
export function fromServer(msg: ChatMessage): ChatMessage {
  if (msg.kind !== "text") return msg;
  const text = stripLegacyTodo(msg.text);
  return text === msg.text ? msg : { ...msg, text };
}
