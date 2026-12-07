import {
  ACCOUNT_PREFIX,
  accountKey,
  DEVICE_ANCHOR_NAME,
  hasVaultRecord,
  isUserId,
  KEPT_NAME,
  LEGACY_POOL_KEY,
  parseLegacyName,
  sessionUserId,
  STATS_NAME,
  storedAccounts,
  TOKEN_HASH_NAME,
  UNNAMED_KINDS,
  type KeyStore,
} from "./accountStorage";
import { AWAITING_PHRASE_KEY } from "./awaitingPhrase";
import { dropUnsealedMediaBlobs, moveLegacyMedia } from "./crypto/mediaCache";
import { isSealedValue, isVaultOpen, openFromStorage, vaultGet, vaultNames } from "./crypto/vault";
import { storageSealed } from "./storageSeal";

/*
 * Moves a browser from the legacy layout (one pool of account items, most of them without an
 * owner in the name) to one namespace per account (`accountStorage.ts`), without a key: a sealed
 * value is bound to its legacy name through the AAD, and that name stays its logical name, so a
 * move is a rename. docs/web-account-storage-plan.md §5.
 *
 * Principles (§5.1): nothing a build before this layout would have kept is deleted, and nothing it
 * would have erased is kept readable. Every move writes the new key, reads it back, then removes
 * the old one, so a crash leaves both and the next run only removes the old. There is no journal:
 * each run looks at storage and does what is left, on every load and after every unlock. A legacy
 * copy beside a namespaced one is the newer (only an older build writes legacy names) and wins.
 *
 * Where a hashed item's owner cannot be told without a key — a browser that held two vaults —
 * it stays under its legacy name, in the legacy pool, until an account's unlock claims it by
 * opening it (`claimLegacyPool`). What nobody claims stays until the last candidate leaves (D4).
 */

export type LoadMigration = { moved: number; deleted: number; pooled: number; failed: number };
type LegacyPool = { v: 1; candidates: string[]; claimed: string[] };

const SESSION_KEY = "shroud.session";
const PENDING_KEY = "shroud.wipe-pending";
const PIN_PREFIX = "shroud.pin.";
const VAULT_PREFIX = "shroud.vault.";
/** The channel a build before this layout listens on; "wipe" makes its tabs stop and reload. */
const OLD_CHANNEL = "shroud.device-wipe";
const HASHED = /^[0-9a-f]{64}$/;

/** No room left: the run stops moving, and what is left is read where it is (§5.6). */
class StorageFull extends Error {}

function keysOf(store: KeyStore): string[] {
  const keys: string[] = [];
  for (let i = 0; i < store.length; i++) {
    const key = store.key(i);
    if (key !== null) keys.push(key);
  }
  return keys;
}

/** A legacy name that carries its owner: vault record, identity, token, contact names. */
function namedOwner(key: string): string | null {
  if (key.startsWith(PIN_PREFIX)) return null;
  return parseLegacyName(key)?.userId ?? null;
}

/** A legacy item whose owner only its key can tell: keyed-hash names and the language statistics. */
function isPoolItem(key: string): boolean {
  if (key === STATS_NAME) return true;
  const kind = UNNAMED_KINDS.find((prefix) => key.startsWith(prefix));
  return Boolean(kind && HASHED.test(key.slice(kind.length)));
}

/** A legacy account item the migration still has to place. The PIN hash is never moved. */
function isLegacyItem(key: string): boolean {
  if (key === TOKEN_HASH_NAME || key === DEVICE_ANCHOR_NAME || key === AWAITING_PHRASE_KEY) return true;
  return parseLegacyName(key) !== null && !key.startsWith(PIN_PREFIX);
}

function move(store: KeyStore, from: string, to: string, result: LoadMigration): void {
  const value = store.getItem(from);
  if (value === null) return;
  if (store.getItem(to) !== value) {
    try {
      store.setItem(to, value);
    } catch {
      result.failed++;
      throw new StorageFull();
    }
    if (store.getItem(to) !== value) {
      result.failed++;
      throw new StorageFull();
    }
  }
  store.removeItem(from);
  result.moved++;
}

function readPool(store: KeyStore): LegacyPool | null {
  try {
    const raw = store.getItem(LEGACY_POOL_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as LegacyPool;
    if (parsed.v !== 1 || !Array.isArray(parsed.candidates) || !Array.isArray(parsed.claimed)) return null;
    return parsed;
  } catch {
    return null;
  }
}

/** Records the pool's candidates, merged with any already recorded. */
function writePool(store: KeyStore, candidates: string[]): void {
  const pool = readPool(store) ?? { v: 1, candidates: [], claimed: [] };
  for (const userId of candidates) if (!pool.candidates.includes(userId)) pool.candidates.push(userId);
  try {
    store.setItem(LEGACY_POOL_KEY, JSON.stringify(pool));
  } catch {
    /* no room even for this: the legacy items are read where they are all the same */
  }
}

/** The pool record goes once no legacy item is left for it to stand for. */
function dropEmptyPool(store: KeyStore): void {
  if (store.getItem(LEGACY_POOL_KEY) === null) return;
  if (keysOf(store).some((key) => isPoolItem(key) || namedOwner(key) !== null)) return;
  store.removeItem(LEGACY_POOL_KEY);
}

/** Accounts that may still own items of the legacy pool. */
export function poolCandidates(store: KeyStore = localStorage): string[] {
  return readPool(store)?.candidates ?? [];
}

/**
 * An account leaves the browser: it is no longer a candidate of the legacy pool. Once nobody is,
 * the pool goes, record and items: what nobody claimed can never be opened (D4). True when it went.
 */
export function leaveLegacyPool(userId: string, store: KeyStore = localStorage): boolean {
  const pool = readPool(store);
  if (!pool) return false;
  const me = userId.toLowerCase();
  pool.candidates = pool.candidates.filter((id) => id !== me);
  pool.claimed = pool.claimed.filter((id) => id !== me);
  if (pool.candidates.length > 0) {
    store.setItem(LEGACY_POOL_KEY, JSON.stringify(pool));
    return false;
  }
  for (const key of keysOf(store)) if (isPoolItem(key)) store.removeItem(key);
  store.removeItem(LEGACY_POOL_KEY);
  return true;
}

/** Accounts with a vault record, legacy or namespaced. */
function vaultUsers(store: KeyStore): string[] {
  const users = storedAccounts(store).filter((userId) => store.getItem(accountKey(userId, VAULT_PREFIX + userId)) !== null);
  for (const key of keysOf(store)) {
    const owner = key.startsWith(VAULT_PREFIX) ? namedOwner(key) : null;
    if (owner && !users.includes(owner)) users.push(owner);
  }
  return users;
}

function markKept(store: KeyStore, userId: string): void {
  const key = accountKey(userId, KEPT_NAME);
  if (store.getItem(key) === null) store.setItem(key, new Date().toISOString());
}

/**
 * A legacy vault record beside a namespaced one that differs: an older build signed in again
 * after a rollback (§5.7). The legacy one holds the live PIN guard and wins. What the namespace
 * sealed under the other record is set aside under `old.<n>.`, never deleted.
 */
function setAsideOlderVault(store: KeyStore, userId: string): void {
  const legacy = store.getItem(VAULT_PREFIX + userId);
  const current = store.getItem(accountKey(userId, VAULT_PREFIX + userId));
  if (legacy === null || current === null || legacy === current) return;
  const prefix = `${ACCOUNT_PREFIX}${userId}.`;
  const keys = keysOf(store).filter((key) => key.startsWith(prefix));
  let n = 1;
  while (keys.some((key) => key.startsWith(`${prefix}old.${n}.`))) n++;
  for (const key of keys) {
    const rest = key.slice(prefix.length);
    if (rest.startsWith("old.")) continue;
    const value = store.getItem(key);
    if (value === null || (!isSealedValue(value) && rest !== `vault.${userId}`)) continue;
    store.setItem(`${prefix}old.${n}.${rest}`, value);
    store.removeItem(key);
  }
}

function tellOldTabs(): void {
  try {
    if (typeof BroadcastChannel === "undefined") return;
    const channel = new BroadcastChannel(OLD_CHANNEL);
    channel.postMessage("wipe");
    channel.close();
  } catch {
    /* no other tabs to tell */
  }
}

/**
 * Synchronous, before anything else reads storage. Renames what needs no key; safe to run again
 * at any time. A browser an older build was erasing, or one holding only what an old logout left
 * behind, is not touched here: `finishWipeOnLoad` sweeps it, as it always did.
 */
export function migrateOnLoad(store: KeyStore = localStorage): LoadMigration {
  const result: LoadMigration = { moved: 0, deleted: 0, pooled: 0, failed: 0 };
  let candidates: string[] = [];
  try {
    const keys = keysOf(store);
    if (!keys.some(isLegacyItem)) {
      dropEmptyPool(store);
      return result;
    }
    // 1. A tab still running an older build would keep writing legacy names next to these.
    tellOldTabs();

    // 2–3. Who is here, and whether an older build's rules would sweep this browser anyway.
    const signedIn = sessionUserId(store);
    if (!signedIn && keys.includes(PENDING_KEY)) return result;
    // A session outranks the marker: the wipe dropped the session before it wrote it.
    if (signedIn && keys.includes(PENDING_KEY)) {
      store.removeItem(PENDING_KEY);
      result.deleted++;
    }
    const note = store.getItem(AWAITING_PHRASE_KEY)?.toLowerCase() ?? null;
    const awaiting = note && isUserId(note) && hasVaultRecord(note, store) ? note : null;
    const keptAlready = storedAccounts(store).some((userId) => store.getItem(accountKey(userId, KEPT_NAME)) !== null);
    if (!signedIn && !awaiting && !keptAlready && !keys.includes(LEGACY_POOL_KEY)) return result;

    // 4. Decide who stays before anything moves: a vault beside a session, or without a session
    // or note, is an account signed out with its chats (§1.2), so it is kept.
    const vaults = vaultUsers(store);
    candidates = vaults;
    for (const userId of vaults) if (userId !== signedIn) markKept(store, userId);
    if (vaults.length >= 2 && keys.some(isPoolItem)) writePool(store, vaults);

    // 5. Items that carry their owner's id. Vault records first.
    const named = keys.filter((key) => namedOwner(key) !== null);
    named.sort((a, b) => Number(b.startsWith(VAULT_PREFIX)) - Number(a.startsWith(VAULT_PREFIX)));
    for (const key of named) {
      const owner = namedOwner(key)!;
      if (key.startsWith(VAULT_PREFIX)) setAsideOlderVault(store, owner);
      move(store, key, accountKey(owner, key), result);
    }

    // 6. The single slots: the signed-in account's, else the kept one's.
    const only = vaults.length === 1 ? vaults[0] : null;
    const slotOwner = signedIn ?? awaiting ?? only;
    if (slotOwner) move(store, TOKEN_HASH_NAME, accountKey(slotOwner, TOKEN_HASH_NAME), result);
    const anchorRaw = store.getItem(DEVICE_ANCHOR_NAME);
    if (anchorRaw !== null) {
      let anchorUser: string | null = null;
      try {
        anchorUser = (JSON.parse(anchorRaw) as { username?: string }).username?.toLowerCase() ?? null;
      } catch {
        /* unreadable: it goes to whoever the slot belongs to */
      }
      let sessionName: string | null = null;
      try {
        sessionName = (JSON.parse(store.getItem(SESSION_KEY) ?? "{}") as { user?: { username?: string } }).user?.username?.toLowerCase() ?? null;
      } catch {
        /* no session */
      }
      const anchorOwner = signedIn && anchorUser === sessionName ? signedIn : (awaiting ?? (signedIn ? null : only));
      if (anchorOwner) move(store, DEVICE_ANCHOR_NAME, accountKey(anchorOwner, DEVICE_ANCHOR_NAME), result);
    }
    if (note !== null) {
      if (awaiting) markKept(store, awaiting);
      store.removeItem(AWAITING_PHRASE_KEY);
      result.deleted++;
    }

    // 7. Pre-vault plaintext: the first unlock of its owner seals it, as before.
    for (const key of keysOf(store)) {
      const kind = (["shroud.preview.", "shroud.ratchet.", "shroud.pt."] as const).find((prefix) => key.startsWith(prefix));
      if (!kind || HASHED.test(key.slice(kind.length))) continue;
      const id = key.slice(kind.length);
      // Previews and sessions are `<owner>.<peer>`; a body is the first unlocking account's.
      const owner = kind === "shroud.pt." ? (signedIn ?? awaiting) : id.split(".")[0];
      if (owner && isUserId(owner)) move(store, key, accountKey(owner, key), result);
    }

    // 8. Keyed-hash names and the language statistics: with one vault in the browser they are its
    // account's (anything sealed under another key can never open again); with more, the pool.
    const owners = vaultUsers(store);
    const pooled = keysOf(store).filter(isPoolItem);
    if (owners.length === 1) {
      for (const key of pooled) move(store, key, accountKey(owners[0], key), result);
    } else if (owners.length === 0 && signedIn && !isSealedValue(store.getItem(STATS_NAME))) {
      move(store, STATS_NAME, accountKey(signedIn, STATS_NAME), result);
    } else {
      result.pooled = pooled.length;
    }
    dropEmptyPool(store);
  } catch (error) {
    if (error instanceof StorageFull) writePool(store, candidates);
    // Anything else stops the run here; the next run continues from what it finds.
  }
  return result;
}

/* --- claiming the pool after an unlock -------------------------------------------------------- */

/** Peers `userId` has: its previews' chats, its contact book, and whatever the shell knows. */
function peersOf(userId: string, knownPeers: readonly string[]): Set<string> {
  const peers = new Set<string>([userId, ...knownPeers.map((id) => id.toLowerCase())]);
  for (const name of vaultNames("shroud.preview.", userId)) {
    try {
      const peer = (JSON.parse(vaultGet(name) ?? "{}") as { peer?: unknown }).peer;
      if (typeof peer === "string") peers.add(peer.toLowerCase());
    } catch {
      /* not a preview this account can read */
    }
  }
  try {
    const book = JSON.parse(vaultGet(`shroud.contact-names.${userId}`) ?? "{}") as Record<string, string>;
    for (const id of Object.keys(book)) peers.add(id.toLowerCase());
  } catch {
    /* no book */
  }
  return peers;
}

/**
 * After a vault of `userId` opened: moves the legacy items it can open into its namespace, and
 * whatever of its own a move left behind for lack of space. Exact: an item opens only under the
 * key and AAD it was sealed with. A message body binds its sender into the AAD, which the name
 * does not show, so each sender `userId` knows is tried (§5.4). What does not open stays.
 */
export async function claimLegacyPool(
  userId: string,
  knownPeers: readonly string[] = [],
  store: KeyStore = localStorage,
): Promise<{ claimed: number; left: number }> {
  const me = userId.toLowerCase();
  if (!isVaultOpen(me) || storageSealed()) return { claimed: 0, left: 0 };
  const result: LoadMigration = { moved: 0, deleted: 0, pooled: 0, failed: 0 };
  try {
    for (const key of keysOf(store)) {
      if (namedOwner(key) === me) move(store, key, accountKey(me, key), result);
    }
    const items = keysOf(store).filter(isPoolItem);
    // Everything but message bodies first: the previews it claims name the peers to try.
    for (const key of items.filter((name) => !name.startsWith("shroud.pt."))) {
      if (openFromStorage(key, store.getItem(key)) !== null) move(store, key, accountKey(me, key), result);
    }
    const peers = peersOf(me, knownPeers);
    for (const key of items.filter((name) => name.startsWith("shroud.pt."))) {
      const value = store.getItem(key);
      const aads = [key, ...[...peers].map((peer) => `${key}#sender:${peer}`)];
      if (aads.some((aad) => openFromStorage(key, value, aad) !== null)) move(store, key, accountKey(me, key), result);
    }
  } catch {
    /* no room: the rest is read where it is, and claimed on the next unlock */
  }
  const pool = readPool(store);
  if (pool && pool.candidates.includes(me) && !pool.claimed.includes(me)) {
    pool.claimed.push(me);
    try {
      store.setItem(LEGACY_POOL_KEY, JSON.stringify(pool));
    } catch {
      /* claims again next time */
    }
  }
  try {
    dropEmptyPool(store);
  } catch {
    /* storage unavailable */
  }
  return { claimed: result.moved, left: keysOf(store).filter(isPoolItem).length };
}

/**
 * Moves `userId`'s entries from the legacy media database into its own (§5.5). With only this
 * account's vault in the browser, every sealed entry is its own or can never be opened again,
 * so all of them move, no key needed. With more, only what opens with its open vault moves.
 */
export async function migrateLegacyMedia(
  userId: string,
  store: KeyStore = localStorage,
): Promise<{ moved: number; left: number }> {
  const me = userId.toLowerCase();
  if (storageSealed()) return { moved: 0, left: 0 };
  const vaults = vaultUsers(store);
  if (vaults.length === 1 && vaults[0] === me) return moveLegacyMedia(me, "all");
  if (!isVaultOpen(me)) return { moved: 0, left: 0 };
  return moveLegacyMedia(me, "opens-with-key");
}

/** On load, locked or not: a browser with one vault has its media moved before any unlock. */
export async function migrateMediaOnLoad(store: KeyStore = localStorage): Promise<void> {
  try {
    const vaults = vaultUsers(store);
    if (vaults.length === 1) await migrateLegacyMedia(vaults[0], store);
  } catch {
    /* storage unavailable: the next load tries again */
  }
}

/**
 * After a vault opened: its media moves, then the clear pre-vault entries go, as they did at
 * every unlock before this layout. The page does not wait for it; reads find what has not moved.
 */
export async function claimLegacyMedia(userId: string, store: KeyStore = localStorage): Promise<void> {
  await migrateLegacyMedia(userId, store);
  await dropUnsealedMediaBlobs();
}
