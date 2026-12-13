import type { ListEntry } from "../components/ChatList";
import { loadPreview } from "../crypto/plaintextCache";
import { listTimestamp } from "../format";
import { stripLegacyTodo } from "./codec";
import { NOTES_KEY } from "./identity";
import { NOTES_TITLE, notesListSubtitle } from "./presentation";

/**
 * The Notes row's preview line: the newest note as the cache holds it under my own id, without
 * the "You:" prefix every note would carry and without a legacy to-do marker (the cache keeps
 * the line as it was decoded, before the codec ran), or the empty-state line.
 */
export function notesPreviewLine(me: string): string {
  const preview = loadPreview(me, me);
  if (!preview) return notesListSubtitle("");
  if (preview.failed) return "Encrypted message";
  return notesListSubtitle(stripLegacyTodo(preview.text));
}

/**
 * The "Notes to me" row: bookmark avatar, newest note and its time; never presence, unread,
 * mute or typing. `previewRev` is the cache revision the caller re-reads it on.
 */
export function notesEntry(me: string, previewRev: number): ListEntry {
  void previewRev;
  return {
    id: NOTES_KEY,
    username: NOTES_TITLE,
    subtitle: notesPreviewLine(me),
    timestamp: listTimestamp(loadPreview(me, me)?.at ?? null) || undefined,
    online: false,
    notes: true,
  };
}

/** True when a row matches the chat search: its name or its preview, case-insensitive. */
function matches(entry: ListEntry, query: string): boolean {
  const q = query.trim().toLowerCase();
  return !q || entry.username.toLowerCase().includes(q) || entry.subtitle.toLowerCase().includes(q);
}

/** The chat list: Notes pinned first, then the chats; a search filters Notes like any row. */
export function chatListWithNotes(notes: ListEntry, chats: ListEntry[], query: string): ListEntry[] {
  return [notes, ...chats].filter((entry) => matches(entry, query));
}

/** True when the list holds no chat besides the pinned Notes row: the "No chats yet" state. */
export function onlyNotes(entries: ListEntry[]): boolean {
  return entries.every((entry) => entry.notes === true);
}
