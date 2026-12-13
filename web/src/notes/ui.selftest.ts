/**
 * Notes in the chat list: the "Notes to me" row comes first, also with no chats, reads its
 * preview from the cache under my own id (legacy to-do marker stripped, no "You:" prefix,
 * the empty-state line when there is none), and a search filters it like any other row.
 * Run: `npm test -- notes/ui`.
 */
import type { ListEntry } from "../components/ChatList";

function memoryStorage(map: Map<string, string>): Storage {
  return {
    getItem: (key: string) => (map.has(key) ? map.get(key)! : null),
    setItem: (key: string, value: string) => {
      map.set(key, String(value));
    },
    removeItem: (key: string) => {
      map.delete(key);
    },
    key: (index: number) => [...map.keys()][index] ?? null,
    get length() {
      return map.size;
    },
    clear: () => map.clear(),
  };
}

Object.defineProperty(globalThis, "localStorage", { value: memoryStorage(new Map()), configurable: true });
Object.defineProperty(globalThis, "sessionStorage", { value: memoryStorage(new Map()), configurable: true });
Object.defineProperty(globalThis, "window", { value: globalThis, configurable: true });

function check(ok: boolean, what: string): void {
  if (!ok) throw new Error(`notes ui selftest failed: ${what}`);
}

const ME = "6ba7b810-9dad-11d1-80b4-00c04fd430c8";
const PEER = "9c5b94b1-35ad-49bb-b118-8e8fc24abf80";

const { createVault, derivePinSecrets } = await import("../crypto/vault");
const { replacePreview } = await import("../crypto/plaintextCache");
const { NOTES_KEY } = await import("./identity");
const { NOTES_EMPTY_LINE, NOTES_TITLE } = await import("./presentation");
const { chatListWithNotes, notesEntry, notesPreviewLine, onlyNotes } = await import("./ui");

const secrets = await derivePinSecrets("123456", new Uint8Array(16), 1);
createVault(ME, { secrets, pepper: new Uint8Array(32).fill(7), guardId: "guard" }, new Uint8Array(32).fill(9));

// No note yet: the empty-state line, no time.
check(notesPreviewLine(ME) === NOTES_EMPTY_LINE, "no preview shows the empty-state line");
const empty = notesEntry(ME, 0);
check(empty.id === NOTES_KEY, "the row is keyed by the Notes key");
check(empty.username === NOTES_TITLE && NOTES_TITLE === "Notes to me", "the row is titled Notes to me");
check(empty.subtitle === NOTES_EMPTY_LINE, "an empty Notes row shows the empty-state line");
check(!empty.timestamp, "an empty Notes row has no time");
check(empty.notes === true && empty.online === false, "a bookmark row with no presence");
check(!empty.unread && !empty.muted && !empty.newReactions && !empty.activity, "no unread, mute, heart or typing");

// A legacy to-do note: the 8-character marker goes, and no "You:" prefix.
const at = "2026-12-13T10:00:00.000Z";
replacePreview(ME, ME, { id: "n1", text: "[todo:1]buy milk", at, isMine: true, failed: false });
check(notesPreviewLine(ME) === "buy milk", "the legacy marker is stripped from the preview");
const entry = notesEntry(ME, 1);
check(entry.subtitle === "buy milk", "the row shows the newest note");
check(Boolean(entry.timestamp), "the row shows the newest note's time");
replacePreview(ME, ME, { id: "n2", text: "x", at, isMine: true, failed: true });
check(notesPreviewLine(ME) === "Encrypted message", "a note that did not open reads as encrypted");
replacePreview(ME, ME, { id: "n3", text: "[todo:0]buy milk", at, isMine: true, failed: false });

// Always first, also with an empty conversation list.
const chat: ListEntry = { id: PEER, username: "Alice", subtitle: "You: hello", online: false };
const both = chatListWithNotes(notesEntry(ME, 2), [chat], "");
check(both.length === 2 && both[0].id === NOTES_KEY && both[1].id === PEER, "Notes is first, then the chats");
const alone = chatListWithNotes(notesEntry(ME, 2), [], "");
check(alone.length === 1 && alone[0].id === NOTES_KEY, "Notes is listed with no chats at all");

// Search: by title or preview, like any row; filtered out when neither matches.
check(chatListWithNotes(notesEntry(ME, 2), [chat], "zebra").length === 0, "a query matching nothing hides Notes too");
const byChat = chatListWithNotes(notesEntry(ME, 2), [chat], "alice");
check(byChat.length === 1 && byChat[0].id === PEER, "a query matching only a chat hides Notes");
const byTitle = chatListWithNotes(notesEntry(ME, 2), [chat], "  NOTES ");
check(byTitle.length === 1 && byTitle[0].id === NOTES_KEY, "Notes matches its title, trimmed and case-insensitive");
const byPreview = chatListWithNotes(notesEntry(ME, 2), [chat], "milk");
check(byPreview.length === 1 && byPreview[0].id === NOTES_KEY, "Notes matches its preview");
check(chatListWithNotes(notesEntry(ME, 2), [chat], "todo").length === 0, "the stripped marker is not searchable");

// The empty state: the pinned Notes row alone still counts as "No chats yet".
check(onlyNotes(alone), "Notes alone is an empty chat list");
check(onlyNotes([]), "no rows at all is empty");
check(!onlyNotes(both), "a chat besides Notes is not empty");
