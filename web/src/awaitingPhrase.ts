import { ACCOUNT_PREFIX, accountKey, hasVaultRecord, KEPT_NAME, parseAccountKey, type ReadStore } from "./accountStorage";

/*
 * A browser can be signed out and still keep an account's chats: Forgot PIN, too many wrong PINs,
 * "Use a different account" on the phrase step, and 14 idle days all drop the session and leave
 * the vault for the phrase to open again. The account is then *kept*: `shroud.a.<U>.kept` holds
 * the time it was signed out. Without it the next page load takes that data for what an old logout
 * left behind and deletes it (`finishWipeOnLoad`).
 *
 * The mark only stands for sealed data: it counts only while that account's vault record is
 * there. Log Out and a removal never leave it, and an interrupted wipe outranks it. Each account
 * has its own, so a second account signing out does not unmark the first (plan P7).
 */

/** The single note builds before per-account storage wrote; read only by the migration. */
export const AWAITING_PHRASE_KEY = "shroud.awaiting-phrase";

function keysOf(store: ReadStore): string[] {
  const keys: string[] = [];
  for (let i = 0; i < store.length; i++) {
    const key = store.key(i);
    if (key !== null) keys.push(key);
  }
  return keys;
}

/** Kept accounts whose vault is still here, the most recently kept first. */
export function keptAccounts(store?: ReadStore): string[] {
  try {
    const from = store ?? localStorage;
    const kept: { userId: string; at: string }[] = [];
    for (const key of keysOf(from)) {
      if (!key.startsWith(ACCOUNT_PREFIX)) continue;
      const parsed = parseAccountKey(key);
      if (!parsed?.userId || parsed.logicalName !== KEPT_NAME) continue;
      if (!hasVaultRecord(parsed.userId, from)) continue;
      kept.push({ userId: parsed.userId, at: from.getItem(key) ?? "" });
    }
    return kept.sort((a, b) => (a.at < b.at ? 1 : a.at > b.at ? -1 : 0)).map((k) => k.userId);
  } catch {
    return [];
  }
}

/** True while a signed-out browser keeps some account's sealed chats for the phrase. */
export function isAwaitingPhrase(store?: ReadStore): boolean {
  return keptAccounts(store).length > 0;
}

/** The session of `userId` is about to go and its sealed chats stay. */
export function awaitPhrase(userId: string): void {
  try {
    localStorage.setItem(accountKey(userId, KEPT_NAME), new Date().toISOString());
  } catch {
    /* quota or storage unavailable: without the mark the next load sweeps, as it always did */
  }
}

/** `userId` is signed in again. Another account's sign-in leaves its mark alone. */
export function endPhraseWait(userId: string): void {
  try {
    localStorage.removeItem(accountKey(userId, KEPT_NAME));
    if (localStorage.getItem(AWAITING_PHRASE_KEY) === userId.toLowerCase()) localStorage.removeItem(AWAITING_PHRASE_KEY);
  } catch {
    /* storage unavailable: there is no mark */
  }
}

/**
 * The data must go after all: this browser was removed, and nobody is signed in. Only a removal
 * that names no account (the worker's push, until plan step 6) comes here: every kept account is
 * unmarked, as the one note was before. A named removal wipes only its account.
 */
export function forgetAwaitingPhrase(): void {
  try {
    for (const key of keysOf(localStorage)) {
      if (key === AWAITING_PHRASE_KEY || parseAccountKey(key)?.logicalName === KEPT_NAME) localStorage.removeItem(key);
    }
  } catch {
    /* storage unavailable: there is nothing in it to protect either */
  }
}
