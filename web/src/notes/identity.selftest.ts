import { forgetDecryptedState } from "../messaging";
import {
  forgetSelfConversation, isNotes, knownSelfConversation, maybeSelfConversation, NOTES_KEY,
  rememberSelfConversation, serverPeer, storeKey,
} from "./identity";

const ME = "6ba7b810-9dad-11d1-80b4-00c04fd430c8";
const PEER = "3f2504e0-4f89-41d3-9a0c-0305e82c3301";
const C = "aaaaaaaa-0000-4000-8000-000000000001";
const OTHER = "bbbbbbbb-0000-4000-8000-000000000002";

function check(ok: boolean, what: string): void {
  if (!ok) throw new Error(`identity selftest failed: ${what}`);
}

check(isNotes(NOTES_KEY.toUpperCase()), "isNotes is case-insensitive");
check(!isNotes(PEER), "peer is not notes");
check(serverPeer(NOTES_KEY, ME) === ME, "notes key maps to me");
check(serverPeer(NOTES_KEY.toUpperCase(), ME.toUpperCase()) === ME, "upper-case notes maps to me");
check(serverPeer(PEER, ME) === PEER, "peer maps to itself");
check(serverPeer(PEER.toUpperCase(), ME) === PEER, "peer is lowercased");
check(storeKey(ME, ME) === NOTES_KEY, "me maps to notes key");
check(storeKey(ME.toUpperCase(), ME) === NOTES_KEY, "upper-case me maps to notes key");
check(storeKey(PEER.toUpperCase(), ME) === PEER, "peer store key is lowercased");

forgetSelfConversation();
check(knownSelfConversation() === null, "nothing remembered at first");
rememberSelfConversation(C);
check(knownSelfConversation() === C, "remembered");
check(maybeSelfConversation({ conversation_id: C, sender_user_id: ME }, ME, [C]), "my message in the self conversation");
check(!maybeSelfConversation({ conversation_id: C, sender_user_id: PEER }, ME, [C]), "a peer's message is not a note");
check(!maybeSelfConversation({ conversation_id: OTHER, sender_user_id: ME }, ME, [C, OTHER]), "my message in a listed peer chat");
check(maybeSelfConversation({ conversation_id: OTHER, sender_user_id: ME }, ME, [C]), "my message in an unlisted conversation");

forgetSelfConversation();
check(knownSelfConversation() === null, "forgotten");
rememberSelfConversation(C);
forgetDecryptedState();
check(knownSelfConversation() === null, "forgetDecryptedState drops the remembered self conversation");
