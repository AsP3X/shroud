import { api } from "../api/client";
import type { IdentityMaterial } from "../crypto/identity";
import {
  fetchLatest,
  forgetMessageLocally,
  hydratePreviews,
  loadHistoryPage,
  sendText,
  type ChatMessage,
  type HistoryCursor,
  type HistoryPage,
} from "../messaging";
import { envelopeExtras, fromServer } from "./codec";
import { loadPreview, replacePreview } from "../crypto/plaintextCache";
import { rememberSelfConversation, serverPeer, wasNoteDeleted, NOTES_KEY } from "./identity";

export { markDeletedWhileSending, markNoteDeleted, unmarkNoteDeleted, wasDeletedWhileSending } from "./identity";

/**
 * Notes as the server listed them, minus those deleted here (`markNoteDeleted`): a response read
 * before the server's delete committed must not bring one back. Decoding already cached the body
 * (and maybe the Notes preview line), so that goes too; the caller rewrites the line from the
 * thread it shows.
 */
export function withoutDeletedNotes(me: string, messages: ChatMessage[]): ChatMessage[] {
  const kept = messages.filter((m) => !wasNoteDeleted(m.id));
  if (kept.length === messages.length) return messages;
  const peer = serverPeer(NOTES_KEY, me);
  const quoted = loadPreview(me, peer)?.id;
  for (const m of messages) {
    if (!wasNoteDeleted(m.id)) continue;
    forgetMessageLocally(m.id);
    if (quoted && quoted.toLowerCase() === m.id.toLowerCase()) replacePreview(me, peer, null);
  }
  return kept;
}

/** A page of Notes: the self conversation's history, legacy to-dos shown as text, its id remembered. */
export async function loadNotesPage(
  token: string,
  me: string,
  material: IdentityMaterial,
  before: HistoryCursor | null = null,
): Promise<HistoryPage> {
  const page = await loadHistoryPage(token, me, serverPeer(NOTES_KEY, me), material, before);
  if (page.conversationId) rememberSelfConversation(page.conversationId);
  return { ...page, messages: withoutDeletedNotes(me, page.messages).map(fromServer) };
}

/** The open Notes thread's poll: notes not in `knownIds` yet, legacy to-dos shown as text. */
export async function latestNotes(
  token: string,
  me: string,
  material: IdentityMaterial,
  knownIds: Set<string>,
): Promise<Awaited<ReturnType<typeof fetchLatest>>> {
  const latest = await fetchLatest(token, me, serverPeer(NOTES_KEY, me), material, knownIds);
  return { ...latest, messages: withoutDeletedNotes(me, latest.messages).map(fromServer) };
}

/**
 * Fills the Notes row's preview from the newest note. The self conversation is not in the chat
 * list, so the list's own preview pass never reaches it; called once per unlock.
 */
export async function refreshNotesPreview(token: string, me: string, material: IdentityMaterial): Promise<void> {
  // "Now" as the last activity: any stored line is older, so the newest note is read.
  await hydratePreviews(token, me, [{ id: serverPeer(NOTES_KEY, me), lastMessageAt: new Date().toISOString() }], material);
}

/** The `peerUserId` every `send*` helper takes for Notes: your own id, so the note seals to you. */
export function notesSendTarget(me: string): string {
  return serverPeer(NOTES_KEY, me);
}

/**
 * A note the send helpers returned, shown as the server shows it. The helpers' result carries no
 * conversation id, so one is remembered only when the caller has it; otherwise it is learned from
 * history pages and live ingest.
 */
export function adoptSent(sent: ChatMessage, wire: { conversationId?: string } | null): ChatMessage {
  if (wire?.conversationId) rememberSelfConversation(wire.conversationId);
  return fromServer(sent);
}

/**
 * The Notes text send: sealed to me like any note, with the codec's note data (`envelopeExtras`,
 * none in v1, so the wire is the ordinary text envelope), and shown as the server shows it.
 */
export async function sendNoteText(
  opts: Omit<Parameters<typeof sendText>[0], "peerUserId" | "extras">,
): Promise<ChatMessage> {
  const sent = await sendText({ ...opts, peerUserId: notesSendTarget(opts.me), extras: envelopeExtras() });
  return adoptSent(sent, null);
}

/**
 * Deletes one note for me. A note still sending has no server copy yet, so only its local copy
 * goes; the caller marks it with `markDeletedWhileSending` and deletes the real id once it lands.
 * A sent note's local copy goes only once the server's has: a failed call rejects and leaves
 * both, so the note is still readable where it still exists.
 */
export async function deleteNote(token: string, messageId: string, opts: { pending: boolean }): Promise<void> {
  if (!opts.pending) await api.deleteMessage(token, messageId, "me");
  forgetMessageLocally(messageId);
}

/** Deletes every note for me (`DELETE /conversations/{me}?scope=me`); never for everyone. */
export async function deleteAllNotes(token: string, me: string): Promise<void> {
  await api.deleteConversation(token, serverPeer(NOTES_KEY, me), "me");
}
