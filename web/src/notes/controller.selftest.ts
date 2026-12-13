/**
 * The app shell's Notes flows (`controller.ts`) against a fake shell: deletes from another
 * device, single deletes (sent and still sending), a send landing after its delete, "Delete All
 * Notes" with a note in flight, live notes and the preview heal.
 * Run: `npm test -- notes/controller`.
 */
import type { IdentityMaterial } from "../crypto/identity";
import type { ChatMessage } from "../messaging";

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
  if (!ok) throw new Error(`notes controller selftest failed: ${what}`);
}

const ME = "6ba7b810-9dad-11d1-80b4-00c04fd430c8";
const TOKEN = "session-token-for-the-selftest";
const SENT = "a1a1a1a1-0000-4000-8000-000000000001";
const LANDED = "a1a1a1a1-0000-4000-8000-000000000002";
const FAILS = "a1a1a1a1-0000-4000-8000-000000000003";

const calls: { method: string; path: string; query: string }[] = [];
globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  const url = new URL(String(input), "https://shroud.test");
  const method = init?.method ?? "GET";
  calls.push({ method, path: url.pathname, query: url.search });
  const json = (status: number, body: unknown) =>
    new Response(status === 204 ? null : JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
  if (method === "DELETE" && url.pathname === `/api/v1/messages/${FAILS}`) {
    return json(500, { error: { code: "INTERNAL", message: "try again" } });
  }
  if (method === "DELETE" && url.pathname.startsWith("/api/v1/messages/")) return json(204, null);
  if (method === "DELETE" && url.pathname === `/api/v1/conversations/${ME}`) {
    return json(200, { cleared_for_me: true, cleared_for_peer: false, tombstoned: 0, contact_removed: false });
  }
  return json(404, { error: { code: "NOT_FOUND", message: url.pathname } });
}) as typeof fetch;

const { createVault, derivePinSecrets } = await import("../crypto/vault");
const { loadPreview, replacePreview } = await import("../crypto/plaintextCache");
const { notesController } = await import("./controller");
const { beginNotesSession, wasDeletedWhileSending, wasNoteDeleted } = await import("./identity");

const secrets = await derivePinSecrets("123456", new Uint8Array(16), 1);
createVault(ME, { secrets, pepper: new Uint8Array(32).fill(7), guardId: "guard" }, new Uint8Array(32).fill(9));
beginNotesSession(ME);

function note(id: string, extra: Partial<ChatMessage> = {}): ChatMessage {
  return {
    id,
    senderUserId: ME,
    text: `note ${id.slice(-1)}`,
    createdAt: `2026-12-13T10:00:0${id.slice(-1)}.000Z`,
    isMine: true,
    deleted: false,
    failed: false,
    kind: "text",
    ...extra,
  };
}

/** A fake shell: one thread, Notes open or not, and a log of what the controller asked for. */
function shell(open: boolean, initial: ChatMessage[]) {
  const state = {
    open,
    thread: initial,
    error: null as string | null,
    previewBumps: 0,
    discarded: [] as string[],
    dropped: new Set<string>(),
    confirmed: new Map<string, string>(),
    forgotNotes: 0,
    replyCleared: 0,
  };
  const controller = notesController({
    me: ME,
    token: TOKEN,
    material: () => null as IdentityMaterial | null,
    notesOpen: () => state.open,
    thread: () => state.thread,
    setThread: (apply) => {
      state.thread = apply(state.thread);
    },
    merge: (primary, extra) => {
      const ids = new Set(primary.map((m) => m.id));
      return [...primary, ...extra.filter((m) => !ids.has(m.id))].sort((a, b) => a.createdAt.localeCompare(b.createdAt));
    },
    clearReplyTo: () => {
      state.replyCleared += 1;
    },
    showError: (text) => {
      state.error = text;
    },
    bumpPreview: () => {
      state.previewBumps += 1;
    },
    alive: () => true,
    discard: (id) => {
      state.discarded.push(id);
    },
    confirmedId: (localId) => state.confirmed.get(localId),
    dropSend: (localId) => {
      state.dropped.add(localId);
    },
    undropSend: (localId) => state.dropped.delete(localId),
    forgetNotes: () => {
      state.forgotNotes += 1;
    },
  });
  return { state, controller };
}

/* Deleted on another device: a held note leaves the open thread; an unknown one changes nothing. */
{
  const { state, controller } = shell(true, [note(SENT), note(LANDED)]);
  controller.removeRemotely(SENT.toUpperCase());
  check(state.thread.length === 1 && state.thread[0].id === LANDED, "a held note leaves the thread");
  check(state.previewBumps === 1, "the list line is re-read");
  calls.length = 0;
  const before = state.thread;
  controller.removeRemotely("ffffffff-0000-4000-8000-000000000000");
  check(state.thread === before && calls.length === 0 && state.previewBumps === 1, "an unknown id is a no-op (Review Focus 4)");
}

/* A single delete of a sent note: the server copy goes for me first, then the bubble. */
{
  const { state, controller } = shell(true, [note(SENT)]);
  calls.length = 0;
  await controller.deleteOne(note(SENT));
  check(calls.length === 1 && calls[0].path === `/api/v1/messages/${SENT}` && calls[0].query === "?scope=me", "deleted for me");
  check(state.thread.length === 0 && wasNoteDeleted(SENT), "gone from the thread and marked deleted");
}

/* A failed delete keeps the note on screen with the error, and unmarks it. */
{
  const { state, controller } = shell(true, [note(FAILS)]);
  await controller.deleteOne(note(FAILS));
  check(state.thread.length === 1 && state.error === "try again", "a failed delete keeps the note and says why");
  check(!wasNoteDeleted(FAILS), "a failed delete unmarks it");
}

/* A note still sending: no request now; when its send lands, its server copy is deleted. */
{
  const optimistic = note("pending:one", { pending: true });
  const { state, controller } = shell(true, [optimistic]);
  calls.length = 0;
  await controller.deleteOne(optimistic);
  check(calls.length === 0, "a note still sending makes no request");
  check(state.dropped.has(optimistic.id) && wasDeletedWhileSending(optimistic.id), "it is marked deleted while sending");
  check(state.thread.length === 0, "it leaves the thread at once");
  check(!(await controller.consumeDeletedSend("pending:other", note(LANDED))), "a send not deleted meanwhile shows as usual");
  check(await controller.consumeDeletedSend(optimistic.id, note(LANDED)), "the landed send is consumed");
  check(calls.some((c) => c.path === `/api/v1/messages/${LANDED}` && c.query === "?scope=me"), "its server copy is deleted for me");
  check(wasNoteDeleted(LANDED) && state.thread.length === 0, "and it does not come back");
}

/* Delete All Notes with a note in flight: the in-flight note counts as deleted, as on the apps. */
{
  const inFlight = note("pending:two", { pending: true });
  const failed = note("pending:three", { failed: true });
  const { state, controller } = shell(true, [note(SENT), inFlight, failed]);
  calls.length = 0;
  await controller.deleteAll();
  check(calls.length === 1 && calls[0].path === `/api/v1/conversations/${ME}` && calls[0].query === "?scope=me", "delete all is scope me");
  check(wasDeletedWhileSending(inFlight.id) && state.dropped.has(inFlight.id), "a note still sending is marked deleted");
  check(!state.dropped.has(failed.id), "a failed bubble is not a send to drop");
  check(state.thread.length === 0 && state.forgotNotes === 1, "Notes empties, unsent bubbles included");
  check(await controller.consumeDeletedSend(inFlight.id, note(LANDED)), "its send, landing later, is deleted");
}

/* A failed Delete All changes nothing and says why. */
{
  globalThis.fetch = (async () =>
    new Response(JSON.stringify({ error: { code: "INTERNAL", message: "no" } }), {
      status: 500,
      headers: { "Content-Type": "application/json" },
    })) as typeof fetch;
  const inFlight = note("pending:four", { pending: true });
  const { state, controller } = shell(true, [inFlight]);
  await controller.deleteAll();
  check(state.error === "no" && state.thread.length === 1 && !wasDeletedWhileSending(inFlight.id), "a failed delete all keeps everything");
}

/* Live notes: merged by id into the open thread; dropped when Notes was cleared meanwhile. */
{
  const { state, controller } = shell(true, [note(SENT)]);
  controller.absorbLive(note(SENT), () => false);
  check(state.thread.length === 1, "a note already shown shows once (Review Focus 5)");
  controller.absorbLive(note(LANDED), () => false);
  check(state.thread.length === 2, "a new note is added");
  const closed = shell(false, []);
  closed.controller.absorbLive(note(LANDED), () => false);
  check(closed.state.thread.length === 0 && closed.state.previewBumps === 1, "Notes closed: only the list line");
  const cleared = shell(true, []);
  cleared.controller.absorbLive(note(LANDED), () => true);
  check(cleared.state.thread.length === 0 && cleared.state.previewBumps === 0, "cleared meanwhile: nothing shows");
}

/* The preview heal: only for Notes, only when the line is missing, from the thread on screen. */
{
  const { controller } = shell(true, [note(SENT)]);
  replacePreview(ME, ME, null);
  check(!controller.healPreview("3f2504e0-4f89-41d3-9a0c-0305e82c3301", () => [note(SENT)]), "not for a peer chat");
  check(!controller.healPreview("00000000-0000-4000-8000-6e6f74657321", () => []), "nothing on screen: nothing to heal");
  check(controller.healPreview("00000000-0000-4000-8000-6e6f74657321", () => [note(SENT)]), "healed from the thread");
  check(loadPreview(ME, ME)?.id === SENT, "the line quotes the newest note shown");
  check(!controller.healPreview("00000000-0000-4000-8000-6e6f74657321", () => [note(LANDED)]), "a line already there stays");
}

console.log("notes controller selftest ok");
