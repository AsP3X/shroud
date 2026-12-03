/*
 * A browser can be signed out and still keep its chats: Forgot PIN, too many wrong PINs, "Use a
 * different account" on the phrase step, and 14 idle days all drop the session and leave the
 * vault for the phrase to open again. This note says so. Without it the next page load takes
 * that data for what an old logout left behind and deletes it (`finishWipeOnLoad`).
 *
 * It only stands for sealed data: it names the account, and counts only while that account's
 * vault record is there. Log Out and a removal never leave it, and an interrupted wipe outranks it.
 */
export const AWAITING_PHRASE_KEY = "shroud.awaiting-phrase";
/** Must match `RECORD_PREFIX` in `crypto/vault.ts`. */
const VAULT_PREFIX = "shroud.vault.";

/** True while a signed-out browser keeps sealed chats for the phrase. */
export function isAwaitingPhrase(store?: Pick<Storage, "getItem">): boolean {
  try {
    const from = store ?? localStorage;
    const userId = from.getItem(AWAITING_PHRASE_KEY);
    return Boolean(userId) && from.getItem(VAULT_PREFIX + userId) !== null;
  } catch {
    return false;
  }
}

/** The session is about to go and the sealed chats of `userId` stay. */
export function awaitPhrase(userId: string): void {
  try {
    localStorage.setItem(AWAITING_PHRASE_KEY, userId.toLowerCase());
  } catch {
    /* quota or storage unavailable: without the note the next load sweeps, as it always did */
  }
}

/** `userId` is signed in again. Another account's sign-in leaves the note alone. */
export function endPhraseWait(userId: string): void {
  try {
    if (localStorage.getItem(AWAITING_PHRASE_KEY) === userId.toLowerCase()) forgetAwaitingPhrase();
  } catch {
    /* storage unavailable: there is no note */
  }
}

/** The data must go after all: this browser was removed from the account. */
export function forgetAwaitingPhrase(): void {
  try {
    localStorage.removeItem(AWAITING_PHRASE_KEY);
  } catch {
    /* storage unavailable: there is nothing in it to protect either */
  }
}
