import { api } from "../api/client";
import type { IdentityMaterial } from "../crypto/identity";
import { forgetMessageLocally, loadHistoryPage, type ChatMessage, type HistoryCursor, type HistoryPage } from "../messaging";
import { fromServer } from "./codec";
import { rememberSelfConversation, serverPeer, NOTES_KEY } from "./identity";

export { markDeletedWhileSending, wasDeletedWhileSending } from "./identity";

/** A page of Notes: the self conversation's history, legacy to-dos shown as text, its id remembered. */
export async function loadNotesPage(
  token: string,
  me: string,
  material: IdentityMaterial,
  before: HistoryCursor | null = null,
): Promise<HistoryPage> {
  const page = await loadHistoryPage(token, me, serverPeer(NOTES_KEY, me), material, before);
  if (page.conversationId) rememberSelfConversation(page.conversationId);
  return { ...page, messages: page.messages.map(fromServer) };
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
 * Deletes one note for me. A note still sending has no server copy yet, so there is nothing to
 * call; the caller marks it with `markDeletedWhileSending` and deletes the real id once it lands.
 */
export async function deleteNote(token: string, messageId: string, opts: { pending: boolean }): Promise<void> {
  forgetMessageLocally(messageId);
  if (opts.pending) return;
  await api.deleteMessage(token, messageId, "me");
}

/** Deletes every note for me (`DELETE /conversations/{me}?scope=me`); never for everyone. */
export async function deleteAllNotes(token: string, me: string): Promise<void> {
  await api.deleteConversation(token, serverPeer(NOTES_KEY, me), "me");
}
