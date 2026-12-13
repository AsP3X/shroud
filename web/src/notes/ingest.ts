import type { WireMessage } from "../api/client";
import type { IdentityMaterial } from "../crypto/identity";
import { ingestIncoming, sealedForNotes, type ChatMessage } from "../messaging";
import { fromServer } from "./codec";
import { knownSelfConversation, maybeSelfConversation, rememberSelfConversation, wasNoteDeleted } from "./identity";

/** What a live socket event means for Notes. */
export type NotesEvent =
  | { kind: "note"; message: ChatMessage } // file under NOTES_KEY
  | { kind: "removed"; messageId: string } // drop completely, no tombstone
  | { kind: "cleared" } // all notes gone
  | { kind: "notNotes" }; // let the existing handler run

const NOT_NOTES: NotesEvent = { kind: "notNotes" };

/**
 * A `message.new` for Notes, or `notNotes`. A candidate (mine, in the remembered self
 * conversation or one not listed yet) is a note only when its sealed recipient is me: my message
 * to a brand-new peer from another device is checked before anything is decoded into Notes, so it
 * leaves no preview or cached body there (Review Focus 1). The same dto routed twice gives the same
 * message id; the thread merge dedupes by id. A note this browser deleted is `removed`, undecoded.
 */
export async function routeNewMessage(
  dto: WireMessage,
  me: string,
  listedConversationIds: string[],
  token: string,
  material: IdentityMaterial,
): Promise<NotesEvent> {
  if (!maybeSelfConversation(dto, me, listedConversationIds)) return NOT_NOTES;
  // Deleted here already (Review Focus 3): never decoded, so nothing of it is cached again.
  if (wasNoteDeleted(dto.id)) return { kind: "removed", messageId: dto.id };
  if (!(await sealedForNotes(dto, me, material))) return NOT_NOTES;
  const message = await ingestIncoming(dto, me, me, token, material);
  rememberSelfConversation(dto.conversation_id);
  return { kind: "note", message: fromServer(message) };
}

/**
 * A `message.deleted`: scope `me` is a note deleted on another device and is removed outright.
 * Once the self conversation is known the event must name it; one naming another conversation (or
 * none) is not Notes. An id this device never held is still `removed`; removing it is the caller's
 * no-op (Review Focus 4). `heldNoteIds` is part of the contract but does not change the answer.
 * Any other scope is the existing unsend path.
 */
export function routeDeleted(
  raw: { message_id?: unknown; conversation_id?: unknown; scope?: unknown },
  heldNoteIds: ReadonlySet<string>,
): NotesEvent {
  void heldNoteIds;
  if (raw.scope !== "me" || typeof raw.message_id !== "string" || raw.message_id === "") return NOT_NOTES;
  const self = knownSelfConversation();
  if (self !== null && (typeof raw.conversation_id !== "string" || raw.conversation_id.toLowerCase() !== self)) {
    return NOT_NOTES;
  }
  return { kind: "removed", messageId: raw.message_id };
}

/** A `conversation.deleted` of the self conversation (`user_id` and `peer_user_id` both me) clears Notes. */
export function routeConversationDeleted(raw: { user_id?: unknown; peer_user_id?: unknown }, me: string): NotesEvent {
  if (typeof raw.user_id !== "string" || typeof raw.peer_user_id !== "string") return NOT_NOTES;
  const self = me.toLowerCase();
  return raw.user_id.toLowerCase() === self && raw.peer_user_id.toLowerCase() === self ? { kind: "cleared" } : NOT_NOTES;
}
