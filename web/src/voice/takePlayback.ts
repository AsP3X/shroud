/**
 * Which voice note plays after one that reached its end (docs/voice-takes.md, "Playback").
 * The notes of one recording play as one; anything else stops where it always did.
 */
import type { TakeRef } from "../crypto/mediaPayload";

/** What this needs of a chat message (`ChatMessage` is one). */
export type TakeNote = {
  id: string;
  senderUserId: string;
  kind: string;
  deleted?: boolean;
  /** The take fields of a voice note; null or absent on an ordinary one. */
  voiceTake?: TakeRef | null;
};

/**
 * The note that follows `finishedId` once it has played to its end, or null when playback
 * stops there. `messages` are one chat's.
 *
 * It follows only inside a take: the finished note is not its take's last, and the next is a
 * voice note in this chat from the same sender with the same take id and the next place. A
 * missing note is not skipped, and the same id from another sender is another take: the id is
 * no secret from the person the take was sent to.
 */
export function noteAfter<T extends TakeNote>(finishedId: string, messages: readonly T[]): T | null {
  const finished = messages.find((m) => m.id === finishedId);
  const take = finished && playableTake(finished);
  if (!finished || !take || take.part >= take.count) return null;
  const sender = finished.senderUserId.toLowerCase();
  for (const message of messages) {
    if (message.id === finished.id) continue;
    const next = playableTake(message);
    if (!next || next.id !== take.id || next.part !== take.part + 1) continue;
    if (message.senderUserId.toLowerCase() !== sender) continue;
    return message;
  }
  return null;
}

function playableTake(message: TakeNote): TakeRef | null {
  if (message.kind !== "voice" || message.deleted) return null;
  return message.voiceTake ?? null;
}
