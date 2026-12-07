/*
 * Storage names of account items in localStorage: what one account keeps in this browser, as
 * opposed to the browser's own preferences. Names and nothing else — no crypto, no React, no
 * import from the vault — so the vault, the session code, the wipe and the tests can all use it.
 *
 * A logical name is the name an item has always had, and it stays the item's AAD. Today every
 * item is still stored under that legacy name; docs/web-account-storage-plan.md (step 3) gives
 * each account a namespace of its own, and only `accountKey`/`parseAccountKey` change for it.
 */

const USER_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** Kinds whose name ends in the owning account's id. Longer prefixes first. */
const NAMED_KINDS = [
  "shroud.contact-names.published.",
  "shroud.contact-names.",
  "shroud.vault.",
  "shroud.identity.",
  "shroud.token.",
  /** The pre-vault PIN hash; read and deleted only (plan §2.1). */
  "shroud.pin.",
] as const;

/** Kinds whose name does not say whose they are: keyed hashes, and pre-vault plaintext names. */
const UNNAMED_KINDS = ["shroud.pt.", "shroud.preview.", "shroud.ratchet.", "shroud.peer-key.", "shroud.boxauth."] as const;

/** Account items with one fixed name for every account (plan P9). */
const UNNAMED_SINGLES = ["transcription.languageStats"] as const;

export type ParsedAccountKey = {
  /** The owning account, lowercase; null when the legacy name does not say. */
  userId: string | null;
  logicalName: string;
};

/**
 * The reverse of `accountKey`. Null for anything that is not an item the vault stores: browser
 * preferences, `shroud.session`, and the clear single-slot items (`shroud.token-hash`,
 * `shroud.device-anchor`, `shroud.awaiting-phrase`, `shroud.wipe-pending`), which step 3 gives
 * their own names.
 */
export function parseAccountKey(key: string): ParsedAccountKey | null {
  if ((UNNAMED_SINGLES as readonly string[]).includes(key)) return { userId: null, logicalName: key };
  for (const kind of NAMED_KINDS) {
    if (!key.startsWith(kind) || key.length === kind.length) continue;
    const id = key.slice(kind.length);
    return { userId: USER_ID.test(id) ? id : null, logicalName: key };
  }
  for (const kind of UNNAMED_KINDS) {
    if (key.startsWith(kind) && key.length > kind.length) return { userId: null, logicalName: key };
  }
  return null;
}

/**
 * Storage key of `logicalName` for `userId`. Throws for an id that is not a UUID, so a bad id
 * can never build another account's key, and for a name that is no account item, so a new kind
 * cannot be stored before the plan says where it belongs.
 */
export function accountKey(userId: string, logicalName: string): string {
  if (!USER_ID.test(userId.toLowerCase())) throw new Error("accountStorage: not a user id");
  if (!parseAccountKey(logicalName)) throw new Error("accountStorage: not an account item");
  // Until step 3 of the plan the key is the legacy name itself: nothing a browser stored moves.
  // The AAD is always the logical name, never this key.
  return logicalName;
}
