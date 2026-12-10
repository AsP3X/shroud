/*
 * Storage names of account items in localStorage: what one account keeps in this browser, as
 * opposed to the browser's own preferences. Names and nothing else — no crypto, no React, no
 * import from the vault — so the vault, the session code, the wipe, the migration and the tests
 * can all use it.
 *
 * Every account item of user U lives in U's namespace, `shroud.a.<U>.`, followed by the item's
 * logical name without its leading "shroud.": `shroud.identity.<U>` is stored as
 * `shroud.a.<U>.identity.<U>`. The logical name is the name a build before this layout used (the
 * legacy name) and it stays the item's AAD, so moving an item is a rename and needs no key.
 * docs/web-account-storage-plan.md §3.3.
 */

export const ACCOUNT_PREFIX = "shroud.a.";
export type KeyStore = Pick<Storage, "length" | "key" | "getItem" | "setItem" | "removeItem">;
/** What listing and reading need. */
export type ReadStore = Pick<Storage, "length" | "key" | "getItem">;

const USER_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** Kinds whose legacy name ends in the owning account's id. Longer prefixes first. */
const NAMED_KINDS = [
  "shroud.contact-names.published.",
  "shroud.contact-names.",
  "shroud.vault.",
  "shroud.identity.",
  "shroud.token.",
  /** The pre-vault PIN hash; read and deleted only, never moved (plan §2.1). */
  "shroud.pin.",
] as const;

/** Kinds whose legacy name does not say whose they are: keyed hashes, and pre-vault plaintext names. */
export const UNNAMED_KINDS = ["shroud.pt.", "shroud.preview.", "shroud.ratchet.", "shroud.peer-key.", "shroud.boxauth."] as const;

/** The one account item stored under the same legacy name for every account (plan P9). */
export const STATS_NAME = "transcription.languageStats";

/** Clear per-account facts that must be readable while locked. One slot each in the legacy layout. */
export const TOKEN_HASH_NAME = "shroud.token-hash";
export const DEVICE_ANCHOR_NAME = "shroud.device-anchor";
/** New with this layout: the account is signed out and its sealed chats wait for the phrase. */
export const KEPT_NAME = "shroud.kept";
/** Browser item: who may own the items a mixed legacy browser left unassigned (plan §5.4). */
export const LEGACY_POOL_KEY = "shroud.legacy-pool";
/** A wipe of this account has started and is not yet verified (plan §4.3). Removed last. */
export const WIPE_PENDING_NAME = "shroud.wipe-pending";
/**
 * The account is signed in but not the open one: its session facts (no token: that stays sealed
 * in its vault) and when it was last open. docs/web-account-switching-plan.md §2.
 */
export const SIGNED_IN_NAME = "shroud.signed-in";

/**
 * Writes `session`'s signed-in note: its facts without the token, and when it was last open.
 * False when storage refused it (quota), and the caller keeps the account open instead.
 */
export function writeSignedInNote(session: { user: { id: string } }, at: number = Date.now()): boolean {
  try {
    const stored = { session: { ...session, token: "" }, at };
    localStorage.setItem(accountKey(session.user.id.toLowerCase(), SIGNED_IN_NAME), JSON.stringify(stored));
    return true;
  } catch {
    return false;
  }
}
const SINGLES = [TOKEN_HASH_NAME, DEVICE_ANCHOR_NAME, KEPT_NAME, WIPE_PENDING_NAME, SIGNED_IN_NAME] as const;
/** The media database every account shared before this layout (`crypto/mediaCache.ts`). */
export const LEGACY_MEDIA_DB = "shroud-media";
const MEDIA_DB_PREFIX = `${LEGACY_MEDIA_DB}.`;

const LEGACY_PIN_PREFIX = "shroud.pin.";

export function isUserId(value: string): boolean {
  return USER_ID.test(value);
}

export type ParsedAccountKey = {
  /** The owning account, lowercase; null when a legacy name does not say. */
  userId: string | null;
  logicalName: string;
};

/**
 * A legacy name of an account item, as a build before this layout stored it. Null for browser
 * items, `shroud.session`, the legacy single slots (`shroud.token-hash`, `shroud.device-anchor`,
 * `shroud.awaiting-phrase`, `shroud.wipe-pending`) and anything in a namespace.
 */
export function parseLegacyName(key: string): ParsedAccountKey | null {
  if (key === STATS_NAME) return { userId: null, logicalName: key };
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

/** Whether `logicalName` is a name an account item may have. */
function isLogicalName(logicalName: string): boolean {
  return (SINGLES as readonly string[]).includes(logicalName) || parseLegacyName(logicalName) !== null;
}

/**
 * Storage key of `logicalName` for `userId`. Throws for an id that is not a UUID, so a bad id
 * can never build a key inside another account's namespace, and for a name that is no account
 * item, so a new kind cannot be stored before the plan says where it belongs.
 */
export function accountKey(userId: string, logicalName: string): string {
  const id = userId.toLowerCase();
  if (!USER_ID.test(id)) throw new Error("accountStorage: not a user id");
  if (!isLogicalName(logicalName)) throw new Error("accountStorage: not an account item");
  // The pre-vault PIN hash stays where the old build put it: the first unlock reads and deletes it.
  if (logicalName.startsWith(LEGACY_PIN_PREFIX)) return logicalName;
  const rest = logicalName.startsWith("shroud.") ? logicalName.slice("shroud.".length) : logicalName;
  return `${ACCOUNT_PREFIX}${id}.${rest}`;
}

/**
 * The reverse of `accountKey`. Any key in a namespace parses, including items set aside there
 * (`old.<n>.…`, plan §5.7); so does a legacy PIN hash. Null for everything else.
 */
export function parseAccountKey(key: string): ParsedAccountKey | null {
  if (key.startsWith(ACCOUNT_PREFIX)) {
    const id = key.slice(ACCOUNT_PREFIX.length, ACCOUNT_PREFIX.length + 36);
    const rest = key.slice(ACCOUNT_PREFIX.length + 37);
    if (!USER_ID.test(id) || key[ACCOUNT_PREFIX.length + 36] !== "." || rest === "") return null;
    return { userId: id, logicalName: rest === STATS_NAME ? rest : `shroud.${rest}` };
  }
  if (key.startsWith(LEGACY_PIN_PREFIX)) {
    const id = key.slice(LEGACY_PIN_PREFIX.length);
    if (USER_ID.test(id)) return { userId: id, logicalName: key };
  }
  return null;
}

function keysOf(store: ReadStore): string[] {
  const keys: string[] = [];
  try {
    for (let i = 0; i < store.length; i++) {
      const key = store.key(i);
      if (key !== null) keys.push(key);
    }
  } catch {
    /* storage unavailable */
  }
  return keys;
}

function defaultStore(): KeyStore {
  return localStorage;
}

/** Every storage key in one account's namespace, read before any is changed. */
export function accountKeys(userId: string, store: ReadStore = defaultStore()): string[] {
  const prefix = `${ACCOUNT_PREFIX}${userId.toLowerCase()}.`;
  return keysOf(store).filter((key) => key.startsWith(prefix));
}

/** User ids that own at least one namespaced key, in storage order. */
export function storedAccounts(store: ReadStore = defaultStore()): string[] {
  const users: string[] = [];
  for (const key of keysOf(store)) {
    if (!key.startsWith(ACCOUNT_PREFIX)) continue;
    const parsed = parseAccountKey(key);
    if (parsed?.userId && !users.includes(parsed.userId)) users.push(parsed.userId);
  }
  return users;
}

/** One account's media database: same store, keys and sealed bytes as the shared one had. */
export function mediaDbName(userId: string): string {
  const id = userId.toLowerCase();
  if (!isUserId(id)) throw new Error("not a user id");
  return MEDIA_DB_PREFIX + id;
}

/** The account a media database belongs to; null for the legacy database and anything else. */
export function mediaDbOwner(name: string): string | null {
  if (!name.startsWith(MEDIA_DB_PREFIX)) return null;
  const userId = name.slice(MEDIA_DB_PREFIX.length);
  return isUserId(userId) ? userId : null;
}

/** Whether the account has a vault record, in its namespace or still under the legacy name. */
export function hasVaultRecord(userId: string, store: ReadStore = defaultStore()): boolean {
  const legacy = `shroud.vault.${userId.toLowerCase()}`;
  try {
    return store.getItem(accountKey(userId, legacy)) !== null || store.getItem(legacy) !== null;
  } catch {
    return false;
  }
}

/** The account `shroud.session` names: the one signed in, locked or not. */
export function sessionUserId(store: ReadStore = defaultStore()): string | null {
  try {
    const raw = store.getItem("shroud.session");
    if (!raw) return null;
    const id = (JSON.parse(raw) as { user?: { id?: unknown } }).user?.id;
    return typeof id === "string" && USER_ID.test(id.toLowerCase()) ? id.toLowerCase() : null;
  } catch {
    return null;
  }
}

/* --- clear per-account facts ---------------------------------------------------------------- */

function readSingle(userId: string, name: string, store: ReadStore): string | null {
  try {
    return store.getItem(accountKey(userId, name));
  } catch {
    return null;
  }
}

/** The token hash a removal check asks with (`POST /auth/session-status`). */
export function readTokenHash(userId: string, store: ReadStore = defaultStore()): string | null {
  return readSingle(userId, TOKEN_HASH_NAME, store);
}

export function writeTokenHash(userId: string, hash: string, store: KeyStore = defaultStore()): void {
  store.setItem(accountKey(userId, TOKEN_HASH_NAME), hash);
}

export function removeTokenHash(userId: string, store: KeyStore = defaultStore()): void {
  try {
    store.removeItem(accountKey(userId, TOKEN_HASH_NAME));
  } catch {
    /* storage unavailable */
  }
}

/** Every stored token hash, one per account. */
export function tokenHashes(store: ReadStore = defaultStore()): { userId: string; hash: string }[] {
  const found: { userId: string; hash: string }[] = [];
  for (const userId of storedAccounts(store)) {
    const hash = readTokenHash(userId, store);
    if (hash) found.push({ userId, hash });
  }
  return found;
}

export type DeviceAnchor = { username: string; deviceId: string };

export function writeDeviceAnchor(userId: string, anchor: DeviceAnchor, store: KeyStore = defaultStore()): void {
  store.setItem(
    accountKey(userId, DEVICE_ANCHOR_NAME),
    JSON.stringify({ username: anchor.username.trim().toLowerCase(), deviceId: anchor.deviceId }),
  );
}

function parseAnchor(raw: string | null): DeviceAnchor | null {
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw) as DeviceAnchor;
    return typeof parsed.username === "string" && typeof parsed.deviceId === "string" ? parsed : null;
  } catch {
    return null;
  }
}

/** The device this browser last used for `username`, whichever account it belongs to. */
export function deviceAnchorFor(
  username: string,
  store: ReadStore = defaultStore(),
): { userId: string | null; deviceId: string } | null {
  const wanted = username.trim().toLowerCase();
  for (const userId of storedAccounts(store)) {
    const anchor = parseAnchor(readSingle(userId, DEVICE_ANCHOR_NAME, store));
    if (anchor && anchor.username.toLowerCase() === wanted) return { userId, deviceId: anchor.deviceId };
  }
  // A legacy slot a move could not take yet.
  try {
    const legacy = parseAnchor(store.getItem(DEVICE_ANCHOR_NAME));
    if (legacy && legacy.username.toLowerCase() === wanted) return { userId: null, deviceId: legacy.deviceId };
  } catch {
    /* storage unavailable */
  }
  return null;
}
