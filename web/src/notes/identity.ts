import type { WireMessage } from "../api/client";

/** The local key Notes is stored under on every client; the server knows it as your own id. */
export const NOTES_KEY = "00000000-0000-4000-8000-6e6f74657321";

/** The remembered id of the server's self conversation; memory only, per unlocked session. */
let selfConversationId: string | null = null;

/** True when `key` is the local Notes key (case-insensitive). */
export function isNotes(key: string): boolean {
  return key.toLowerCase() === NOTES_KEY;
}

/** The peer id the server knows a local key by: Notes is the self conversation, so it is `me`. */
export function serverPeer(key: string, me: string): string {
  return isNotes(key) ? me.toLowerCase() : key.toLowerCase();
}

/** The local key a server peer is stored under: your own id is Notes. */
export function storeKey(serverPeer: string, me: string): string {
  return serverPeer.toLowerCase() === me.toLowerCase() ? NOTES_KEY : serverPeer.toLowerCase();
}

/** Remembers which conversation is the self conversation once it has been seen. */
export function rememberSelfConversation(conversationId: string): void {
  selfConversationId = conversationId.toLowerCase();
}

/** The remembered self conversation id, or null before one has been seen. */
export function knownSelfConversation(): string | null {
  return selfConversationId;
}

/** Optimistic ids of notes deleted while their send was still in flight; memory only. */
const deletedWhileSending = new Set<string>();

/** Marks an optimistic note as deleted before its send finished, so a late success never shows it. */
export function markDeletedWhileSending(optimisticId: string): void {
  deletedWhileSending.add(optimisticId.toLowerCase());
}

/** True when the optimistic note was deleted while its send was in flight. */
export function wasDeletedWhileSending(optimisticId: string): boolean {
  return deletedWhileSending.has(optimisticId.toLowerCase());
}

/**
 * Drops the remembered id and the deleted-while-sending marks; called on lock, logout and account
 * switch so neither crosses accounts.
 */
export function forgetSelfConversation(): void {
  selfConversationId = null;
  deletedWhileSending.clear();
}

/**
 * Candidate only: the sender is me and the conversation is either the remembered self one or not
 * in the conversation list yet. The sealed recipient still has to confirm it before it is a note.
 */
export function maybeSelfConversation(
  dto: Pick<WireMessage, "conversation_id" | "sender_user_id">,
  me: string,
  listedConversationIds: string[],
): boolean {
  if (dto.sender_user_id.toLowerCase() !== me.toLowerCase()) return false;
  const id = dto.conversation_id.toLowerCase();
  if (id === selfConversationId) return true;
  return !listedConversationIds.some((listed) => listed.toLowerCase() === id);
}
