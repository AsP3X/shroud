/**
 * Notes sync: history pages read the self conversation and show legacy to-dos as text, the
 * conversation id is remembered, deletes go to the right route (none for a note still sending),
 * and deleted-while-sending marks never cross accounts.
 * Run: `npm test -- notes/sync`.
 */
import type { WireMessage } from "../api/client";
import type { IdentityMaterial } from "../crypto/identity";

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
  if (!ok) throw new Error(`notes sync selftest failed: ${what}`);
}

const ME = "6ba7b810-9dad-11d1-80b4-00c04fd430c8";
const TOKEN = "session-token-for-the-selftest";
const SELF_CONVERSATION = "9c5b94b1-35ad-49bb-b118-8e8fc24abf80";
const NOTE_ID = "a1a1a1a1-0000-4000-8000-000000000001";
const OPT = "optimistic-1";
const FAILING_ID = "a1a1a1a1-0000-4000-8000-000000000002";
const OTHER_ACCOUNT = "3f2504e0-4f89-41d3-9a0c-0305e82c3301";

const calls: { method: string; path: string; query: string }[] = [];
const note: WireMessage = {
  id: NOTE_ID,
  conversation_id: SELF_CONVERSATION,
  sender_user_id: ME,
  sender_device_id: "0f8fad5b-d9cb-469f-a165-70867728950e",
  client_message_id: "c1c1c1c1-0000-4000-8000-000000000001",
  content_type: "text",
  ciphertext: null,
  deleted_for_everyone: false,
  created_at: "2026-12-13T10:00:00.000Z",
};

function reply(status: number, body: unknown): Response {
  return new Response(status === 204 ? null : JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  const url = new URL(String(input), "https://shroud.test");
  const method = init?.method ?? "GET";
  calls.push({ method, path: url.pathname, query: url.search });
  if (method === "GET" && url.pathname === "/api/v1/messages") {
    check(url.searchParams.get("peer_user_id") === ME, "Notes history is read for my own id");
    return reply(200, { conversation_id: SELF_CONVERSATION.toUpperCase(), messages: [note], has_more: false, reaction_seq: 0 });
  }
  if (method === "DELETE" && url.pathname === `/api/v1/conversations/${ME}`) {
    return reply(200, { cleared_for_me: true, cleared_for_peer: false, tombstoned: 0, contact_removed: false });
  }
  if (method === "DELETE" && url.pathname === `/api/v1/messages/${NOTE_ID}`) return reply(204, null);
  if (method === "DELETE" && url.pathname === `/api/v1/messages/${FAILING_ID}`) {
    return reply(500, { error: { code: "INTERNAL", message: "try again" } });
  }
  return reply(404, { error: { code: "NOT_FOUND", message: url.pathname } });
}) as typeof fetch;

const { createVault, derivePinSecrets } = await import("../crypto/vault");
const { loadPlaintext, loadPreview, replacePreview, savePlaintext } = await import("../crypto/plaintextCache");
const {
  beginNotesSession,
  forgetNotesMarks,
  forgetSelfConversation,
  knownSelfConversation,
  markNoteDeleted,
  unmarkNoteDeleted,
  wasNoteDeleted,
} = await import("./identity");
const { forgetDecryptedState } = await import("../messaging");
const {
  adoptSent,
  deleteAllNotes,
  deleteNote,
  latestNotes,
  loadNotesPage,
  markDeletedWhileSending,
  notesSendTarget,
  refreshNotesPreview,
  wasDeletedWhileSending,
} = await import("./sync");

const secrets = await derivePinSecrets("123456", new Uint8Array(16), 1);
createVault(ME, { secrets, pepper: new Uint8Array(32).fill(7), guardId: "guard" }, new Uint8Array(32).fill(9));
const material = {} as IdentityMaterial; // never used: the only note has a cached body

check(notesSendTarget(ME.toUpperCase()) === ME, "the send target is my own id, lower-case");

// History: a stored legacy to-do shows as plain text and the self conversation is remembered.
savePlaintext(NOTE_ID, ME, "[todo:0]x");
check(knownSelfConversation() === null, "nothing remembered before the first page");
const page = await loadNotesPage(TOKEN, ME, material);
check(page.messages.length === 1 && page.messages[0].text === "x", "the legacy marker is stripped");
check(knownSelfConversation() === SELF_CONVERSATION, "the page's conversation id is remembered");

// adoptSent: strips the marker; remembers an id only when there is one.
forgetSelfConversation();
const sent = { ...page.messages[0], text: "[todo:1]y" };
check(adoptSent(sent, null).text === "y", "a sent note is shown without the marker");
check(knownSelfConversation() === null, "no wire: nothing remembered");
adoptSent(sent, {});
check(knownSelfConversation() === null, "no conversation id: nothing remembered");
adoptSent(sent, { conversationId: SELF_CONVERSATION });
check(knownSelfConversation() === SELF_CONVERSATION, "a given conversation id is remembered");

// The poll: new notes only, legacy to-dos shown as text, read from my own id.
const fresh = await latestNotes(TOKEN, ME, material, new Set());
check(fresh.messages.length === 1 && fresh.messages[0].text === "x", "a polled legacy to-do shows as text");
const known = await latestNotes(TOKEN, ME, material, new Set([NOTE_ID]));
check(known.messages.length === 0, "a note already in the thread is not polled again");

// The list's preview line on a fresh unlock: read from the newest note, no thread opened.
replacePreview(ME, ME, null);
await refreshNotesPreview(TOKEN, ME, material);
check(loadPreview(ME, ME)?.id === NOTE_ID, "the Notes preview is filled from the newest note");

// deleteNote: a note still sending makes no call and its local copy goes at once.
calls.length = 0;
savePlaintext(OPT, ME, "still sending");
await deleteNote(TOKEN, OPT, { pending: true });
check(calls.length === 0, "a pending note makes no API call");
check(loadPlaintext(OPT, ME) === null, "a pending note's local copy goes at once");

// A sent note: the server copy goes with scope me, then the local copy.
await deleteNote(TOKEN, NOTE_ID, { pending: false });
check(
  calls.length === 1 && calls[0].method === "DELETE" && calls[0].path === `/api/v1/messages/${NOTE_ID}` && calls[0].query === "?scope=me",
  "a sent note is deleted for me",
);
check(loadPlaintext(NOTE_ID, ME) === null, "a deleted note's local copy goes after the server's");

// A failed delete keeps the local copy: the server still has the note.
savePlaintext(FAILING_ID, ME, "kept");
let failed = false;
try {
  await deleteNote(TOKEN, FAILING_ID, { pending: false });
} catch {
  failed = true;
}
check(failed, "a failed delete rejects, so the caller can say so");
check(loadPlaintext(FAILING_ID, ME) === "kept", "a failed delete keeps the local copy");

// deleteAllNotes
calls.length = 0;
await deleteAllNotes(TOKEN, ME);
check(
  calls.length === 1 && calls[0].method === "DELETE" && calls[0].path === `/api/v1/conversations/${ME}` && calls[0].query === "?scope=me",
  "delete all is the self conversation, scope me",
);

// Deleted while sending: marked across a lock, until the account changes.
beginNotesSession(ME);
check(!wasDeletedWhileSending(OPT), "not marked at first");
markDeletedWhileSending(OPT);
check(wasDeletedWhileSending(OPT), "marked after delete");
forgetDecryptedState();
beginNotesSession(ME.toUpperCase());
check(wasDeletedWhileSending(OPT), "a lock and unlock keeps the mark: a late send still deletes");
beginNotesSession(OTHER_ACCOUNT);
check(!wasDeletedWhileSending(OPT), "an account switch clears the marks");
beginNotesSession(ME);

// Review Focus 3: a note deleted here stays gone from pages and the poll, even when a response
// read before the server's delete lands afterwards; what such a page cached goes with it.
savePlaintext(NOTE_ID, ME, "[todo:0]x");
markNoteDeleted(NOTE_ID.toUpperCase());
check(wasNoteDeleted(NOTE_ID), "marked deleted, case-insensitive");
const pageAfter = await loadNotesPage(TOKEN, ME, material);
check(pageAfter.messages.length === 0, "a note deleted here is filtered out of a history page");
check(loadPlaintext(NOTE_ID, ME) === null, "the body the page cached is forgotten");
check(loadPreview(ME, ME)?.id !== NOTE_ID, "the Notes preview does not quote it");
savePlaintext(NOTE_ID, ME, "[todo:0]x");
const polledAfter = await latestNotes(TOKEN, ME, material, new Set());
check(polledAfter.messages.length === 0, "a note deleted here is filtered out of the poll");
check(loadPlaintext(NOTE_ID, ME) === null, "the body the poll cached is forgotten");

// A failed delete un-marks it: the note still exists and shows again.
unmarkNoteDeleted(NOTE_ID);
savePlaintext(NOTE_ID, ME, "[todo:0]x");
check((await loadNotesPage(TOKEN, ME, material)).messages.length === 1, "an un-marked note shows again");

// The marks outlive a lock (a page read before the delete committed may land after it) and go
// with an account switch or logout.
markNoteDeleted(NOTE_ID);
forgetDecryptedState();
check(knownSelfConversation() === null, "a lock forgets the self conversation id");
check(wasNoteDeleted(NOTE_ID), "a lock keeps the deleted-note marks");
beginNotesSession(OTHER_ACCOUNT);
check(!wasNoteDeleted(NOTE_ID), "another account's session clears the deleted-note marks");
beginNotesSession(ME);
markNoteDeleted(NOTE_ID);
forgetNotesMarks();
check(!wasNoteDeleted(NOTE_ID), "logout clears the deleted-note marks");

// Note data: a cached note carrying "n" comes back from a page with it attached; a v1 note without.
// (A fresh id: the deletes above withdrew NOTE_ID from the cache for this tab.)
note.id = "a1a1a1a1-0000-4000-8000-000000000003";
savePlaintext(note.id, ME, JSON.stringify({ t: "text", c: "with data", to: ME, n: { x: 1 } }));
const dataPage = await loadNotesPage(TOKEN, ME, material);
check(dataPage.messages[0]?.text === "with data", "a note with n shows its body");
check(dataPage.messages[0]?.note?.x === 1, "a page attaches the note data");
