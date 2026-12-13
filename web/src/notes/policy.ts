import { isNotes } from "./identity";

/** What a conversation may do; Notes switches every peer feature off. */
export type ChatPolicy = {
  showsReceipts: boolean;
  sendsTyping: boolean;
  showsPresence: boolean;
  allowsCalls: boolean;
  allowsMute: boolean;
  allowsReactions: boolean;
  countsUnread: boolean;
  allowsDeleteForEveryone: boolean;
  prunedByRetention: boolean;
};

export const PEER_POLICY: ChatPolicy = {
  showsReceipts: true,
  sendsTyping: true,
  showsPresence: true,
  allowsCalls: true,
  allowsMute: true,
  allowsReactions: true,
  countsUnread: true,
  allowsDeleteForEveryone: true,
  prunedByRetention: true,
};

export const NOTES_POLICY: ChatPolicy = {
  showsReceipts: false,
  sendsTyping: false,
  showsPresence: false,
  allowsCalls: false,
  allowsMute: false,
  allowsReactions: false,
  countsUnread: false,
  allowsDeleteForEveryone: false,
  prunedByRetention: false,
};

/** The policy for a local conversation key. */
export function policyFor(key: string): ChatPolicy {
  return isNotes(key) ? NOTES_POLICY : PEER_POLICY;
}
