import { createContext, useContext } from "react";
import { PEER_POLICY, type ChatPolicy } from "../notes/policy";

/** The open chat's policy (`notes/policy.ts`) for the bubbles under it: receipts, reactions. */
export const ChatPolicyContext = createContext<ChatPolicy>(PEER_POLICY);

/** The policy of the chat this component is drawn in; a peer chat's outside any thread. */
export function useChatPolicy(): ChatPolicy {
  return useContext(ChatPolicyContext);
}
