/**
 * Notes ingest: live socket events for Notes. My note (in the remembered self conversation, or in
 * one not listed yet) becomes a note with legacy to-do text shown plain; my message to a brand-new
 * peer from another device is not a note and leaves no trace in Notes (Review Focus 1); a peer's
 * message is not a note; the same note routed twice keeps one id (Review Focus 5); a `me`-scoped
 * delete removes, even an id this device never had (Review Focus 4); deleting the self
 * conversation clears Notes. Real sealed envelopes, as in `messaging.recipient.selftest.ts`.
 * Run: `npm test -- notes/ingest`.
 */
import { x25519 } from "@noble/curves/ed25519.js";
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
  if (!ok) throw new Error(`notes ingest selftest failed: ${what}`);
}

const ME = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const BOB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const ALICE = "a11ce000-0000-4000-8000-000000000001";
const TOKEN = "session-token-for-the-selftest";
const SELF_CONVERSATION = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const BOB_CONVERSATION = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const NEW_ALICE_CONVERSATION = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
const NEW_SELF_CONVERSATION = "ffffffff-ffff-4fff-8fff-ffffffffffff";

function keys(seed: number): { priv: Uint8Array; pub: Uint8Array } {
  const priv = new Uint8Array(32).fill(seed);
  return { priv, pub: x25519.getPublicKey(priv) };
}
const me = keys(1);
const bob = keys(2);
const alice = keys(3);

const calls: string[] = [];
globalThis.fetch = (async (input: RequestInfo | URL) => {
  const url = new URL(String(input), "https://shroud.test");
  calls.push(url.pathname);
  if (url.pathname === `/api/v1/keys/identity/${BOB}`) {
    const { bytesToB64 } = await import("../crypto/bytes");
    return new Response(
      JSON.stringify({ user_id: BOB, device_id: BOB, registration_id: 1, identity_key: bytesToB64(bob.pub) }),
      { status: 200, headers: { "Content-Type": "application/json" } },
    );
  }
  if (/\/delivered$/.test(url.pathname)) return new Response(null, { status: 204 });
  return new Response(JSON.stringify({ error: { code: "NOT_FOUND", message: url.pathname } }), {
    status: 404,
    headers: { "Content-Type": "application/json" },
  });
}) as typeof fetch;

const { createVault, derivePinSecrets } = await import("../crypto/vault");
const { bytesToB64, utf8 } = await import("../crypto/bytes");
const { sealMessage } = await import("../crypto/messageCrypto");
const { loadPlaintext } = await import("../crypto/plaintextCache");
const { deliveryAcksSettled, previewLine } = await import("../messaging");
const { textPayload } = await import("../reply");
const { forgetSelfConversation, knownSelfConversation, markNoteDeleted, rememberSelfConversation } = await import(
  "./identity"
);
const { routeConversationDeleted, routeDeleted, routeNewMessage } = await import("./ingest");

const secrets = await derivePinSecrets("123456", new Uint8Array(16), 1);
createVault(ME, { secrets, pepper: new Uint8Array(32).fill(7), guardId: "guard" }, new Uint8Array(32).fill(9));
const material = { agreementPrivate: me.priv, agreementPublic: me.pub } as IdentityMaterial;

/** An envelope `from` sealed for `to`, as `from`'s client would (v2: no ratchet state needed). */
async function sealed(
  plaintext: string,
  from: { id: string; priv: Uint8Array; pub: Uint8Array },
  to: { id: string; pub: Uint8Array },
): Promise<string> {
  const envelope = await sealMessage({
    plaintext: utf8(plaintext),
    peerUserId: to.id,
    ourUserId: from.id,
    ourPrivate: from.priv,
    ourIdentityPublic: from.pub,
    peerIdentityPublic: to.pub,
  });
  return bytesToB64(envelope);
}

let n = 0;
function wire(from: string, conversationId: string, ciphertext: string): WireMessage {
  n += 1;
  return {
    id: `0000000${n}-0000-4000-8000-000000000000`,
    conversation_id: conversationId,
    sender_user_id: from,
    sender_device_id: "99999999-9999-4999-8999-999999999999",
    client_message_id: crypto.randomUUID(),
    content_type: "text",
    ciphertext,
    deleted_for_everyone: false,
    // Each message a minute after the last: a live message is newer than the preview it may replace.
    created_at: new Date(Date.UTC(2026, 11, 13, 12, n)).toISOString(),
  };
}

const MINE = { id: ME, ...me };
const ME_PEER = { id: ME, pub: me.pub };
const LISTED = [BOB_CONVERSATION, SELF_CONVERSATION];

/* My note in the remembered self conversation: a note, legacy to-do marker stripped. */
rememberSelfConversation(SELF_CONVERSATION);
const todo = wire(ME, SELF_CONVERSATION, await sealed(textPayload("[todo:1]buy milk", null, null, ME), MINE, ME_PEER));
const routed = await routeNewMessage(todo, ME, LISTED, TOKEN, material);
check(routed.kind === "note", "my note in the self conversation is a note");
check(routed.kind === "note" && routed.message.text === "buy milk", "its legacy to-do marker is stripped");
check(routed.kind === "note" && routed.message.id === todo.id && routed.message.isMine, "it keeps its id and is mine");
check(previewLine(ME, ME).startsWith("You: "), "the Notes preview shows it");

/* Review Focus 5: the same note routed twice (echo, or a repeated event) is one id. */
const again = await routeNewMessage(todo, ME, LISTED, TOKEN, material);
check(again.kind === "note" && routed.kind === "note" && again.message.id === routed.message.id, "routed twice, one id");

/* A note in a conversation not listed yet: a note, and that conversation is remembered. */
forgetSelfConversation();
const fresh = wire(ME, NEW_SELF_CONVERSATION, await sealed(textPayload("first note", null, null, ME), MINE, ME_PEER));
const freshRouted = await routeNewMessage(fresh, ME, LISTED, TOKEN, material);
check(freshRouted.kind === "note" && freshRouted.message.text === "first note", "a note in an unlisted conversation is a note");
check(knownSelfConversation() === NEW_SELF_CONVERSATION, "its conversation is remembered as the self conversation");

/*
 * Review Focus 1: my message to a brand-new peer, sent from another device, in a conversation not
 * listed yet. Not a note, and nothing of it lands in Notes: no preview, no cached body.
 */
forgetSelfConversation();
const notesPreviewBefore = previewLine(ME, ME);
const alicePreviewBefore = previewLine(ME, ALICE);
const toAlice = wire(
  ME,
  NEW_ALICE_CONVERSATION,
  await sealed(textPayload("hi Alice", null, null, ALICE), MINE, { id: ALICE, pub: alice.pub }),
);
const aliceRouted = await routeNewMessage(toAlice, ME, LISTED, TOKEN, material);
check(aliceRouted.kind === "notNotes", "my message to a new peer is not a note");
check(previewLine(ME, ME) === notesPreviewBefore, "the Notes preview is unchanged");
check(previewLine(ME, ALICE) === alicePreviewBefore, "no preview is written for the new chat either");
check(loadPlaintext(toAlice.id, ME) === null, "its body is not cached");
check(knownSelfConversation() === null, "its conversation is not remembered as the self conversation");

/* A media payload to a new peer: not a note either. */
const photo = JSON.stringify({ t: "image", mime: "image/jpeg", w: 2, h: 2, k: "a2V5", c: "for Alice", to: ALICE });
const photoToAlice = {
  ...wire(ME, NEW_ALICE_CONVERSATION, await sealed(photo, MINE, { id: ALICE, pub: alice.pub })),
  content_type: "media",
};
check((await routeNewMessage(photoToAlice, ME, LISTED, TOKEN, material)).kind === "notNotes", "nor is a photo to a new peer");
check(previewLine(ME, ME) === notesPreviewBefore, "the Notes preview is still unchanged");

/* My message in a listed peer chat, and a peer's message: not notes, never decoded here. */
const toBob = wire(ME, BOB_CONVERSATION, await sealed(textPayload("hi Bob", null, null, BOB), MINE, { id: BOB, pub: bob.pub }));
check((await routeNewMessage(toBob, ME, LISTED, TOKEN, material)).kind === "notNotes", "my message in Bob's chat is not a note");
const fromBob = wire(BOB, BOB_CONVERSATION, await sealed(textPayload("hi", null, null, ME), { id: BOB, ...bob }, ME_PEER));
check((await routeNewMessage(fromBob, ME, LISTED, TOKEN, material)).kind === "notNotes", "a peer's message is not a note");
check(loadPlaintext(fromBob.id, BOB) === null, "the peer's message is left to the existing handler");
await deliveryAcksSettled();
check(!calls.some((path) => path.endsWith("/delivered")), "routing sends no delivery ack");

/* Deletes. */
const X = "12345678-0000-4000-8000-000000000000";
const removed = routeDeleted({ message_id: X, conversation_id: SELF_CONVERSATION, scope: "me" }, new Set([X]));
check(removed.kind === "removed" && removed.messageId === X, "a held note deleted for me is removed");
const unknown = routeDeleted({ message_id: X, scope: "me" }, new Set());
check(unknown.kind === "removed" && unknown.messageId === X, "an unknown note deleted for me is still `removed` (Review Focus 4)");
check(routeDeleted({ message_id: X, scope: "everyone" }, new Set([X])).kind === "notNotes", "scope everyone is not Notes");
check(routeDeleted({ message_id: X }, new Set()).kind === "notNotes", "no scope is not Notes");
check(routeDeleted({ scope: "me" }, new Set()).kind === "notNotes", "a `me` event without an id is not Notes");

/* With the self conversation known, a `me` delete must name it: another conversation is not Notes. */
rememberSelfConversation(SELF_CONVERSATION);
check(
  routeDeleted({ message_id: X, conversation_id: SELF_CONVERSATION.toUpperCase(), scope: "me" }, new Set()).kind === "removed",
  "a delete in the known self conversation is removed",
);
check(
  routeDeleted({ message_id: X, conversation_id: BOB_CONVERSATION, scope: "me" }, new Set([X])).kind === "notNotes",
  "a `me` delete in another conversation is not Notes once the self conversation is known",
);
check(routeDeleted({ message_id: X, scope: "me" }, new Set()).kind === "notNotes", "a `me` delete naming no conversation is not Notes once it is known");
forgetSelfConversation();

check(routeConversationDeleted({ user_id: ME, peer_user_id: ME }, ME).kind === "cleared", "deleting the self conversation clears Notes");
check(
  routeConversationDeleted({ user_id: ME.toUpperCase(), peer_user_id: ME }, ME.toUpperCase()).kind === "cleared",
  "ids compare case-insensitively",
);
check(routeConversationDeleted({ user_id: ME, peer_user_id: BOB }, ME).kind === "notNotes", "deleting Bob's chat is not Notes");
check(routeConversationDeleted({ user_id: BOB, peer_user_id: ME }, ME).kind === "notNotes", "Bob deleting our chat is not Notes");
check(routeConversationDeleted({}, ME).kind === "notNotes", "a malformed event is not Notes");

/* Note data: a live note carrying "n" keeps it on the message (the codec's decode hook). */
rememberSelfConversation(SELF_CONVERSATION);
const withData = wire(
  ME,
  SELF_CONVERSATION,
  await sealed(JSON.stringify({ t: "text", c: "pinned", to: ME, n: { x: 1 } }), MINE, ME_PEER),
);
const dataRouted = await routeNewMessage(withData, ME, LISTED, TOKEN, material);
check(dataRouted.kind === "note" && dataRouted.message.text === "pinned", "a note with n shows its body");
check(dataRouted.kind === "note" && dataRouted.message.note?.x === 1, "its note data is attached");
check(routed.kind === "note" && routed.message.note == null, "a v1 note carries no note data");

/* Review Focus 3: a note deleted here never comes back in live, and its body is not cached again. */
rememberSelfConversation(SELF_CONVERSATION);
const gone = wire(ME, SELF_CONVERSATION, await sealed(textPayload("deleted here", null, null, ME), MINE, ME_PEER));
markNoteDeleted(gone.id.toUpperCase());
const goneRouted = await routeNewMessage(gone, ME, LISTED, TOKEN, material);
check(goneRouted.kind === "removed" && goneRouted.messageId === gone.id, "a note deleted here is not routed back in");
check(loadPlaintext(gone.id, ME) === null, "its body is not cached again");

console.log("notes ingest selftest ok");
