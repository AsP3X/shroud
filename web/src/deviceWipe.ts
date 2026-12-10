import {
  ACCOUNT_PREFIX,
  accountKey,
  KEPT_NAME,
  LEGACY_POOL_KEY,
  mediaDbName,
  mediaDbOwner,
  parseAccountKey,
  parseLegacyName,
  sessionUserId,
  storedAccounts,
  TOKEN_HASH_NAME,
  WIPE_PENDING_NAME,
} from "./accountStorage";
import { isPreservedStorageKey, othersHere, signedInHere } from "./accountPresence";
import { api, ApiError } from "./api/client";
import { clearRemovalMarker } from "./deviceRemoval";
import { AWAITING_PHRASE_KEY, keptAccounts } from "./awaitingPhrase";
import { closeMediaDb, MEDIA_DB_NAME } from "./crypto/mediaCache";
import { forgetPeerKeyCache } from "./crypto/peerIdentity";
import { closeVault } from "./crypto/vault";
import { closeShownNotifications, forgetPushRegistration, hasPushRegistration } from "./notifications/push";
import { mirrorSignedIn } from "./notifications/workerState";
import { leaveLegacyPool } from "./storageMigration";
import { sealStorage, storageSealed } from "./storageSeal";

/*
 * Logging out leaves nothing of the account in this browser: decrypted messages and chat
 * previews, cached photos, videos and voice notes, the identity key, ratchet sessions, the PIN,
 * the session token, every preference and the push registration (the service worker, its
 * subscription and any notification still on screen). The origin belongs to Shroud, so
 * "everything" is literal — local and session storage are emptied, every IndexedDB database is
 * deleted — and a final pass proves it. One thing stays: the Whisper model weights, public files that cost
 * hundreds of megabytes to fetch again. The device-id anchor goes too; at the 5-device cap the
 * server hands the next login a device nobody is signed in on.
 *
 * A wipe that is interrupted (tab closed, crash) is finished on the next page load: a marker is
 * written as it starts and removed only once the verify step passes.
 *
 * All of that is for one account (docs/web-account-storage-plan.md §4.3, `WipeScope`). Another
 * account kept in the same browser, waiting for its phrase, keeps its namespace, its media
 * database, the service worker and the push subscription. The browser's own items (theme,
 * preferences) go with the signed-in account (D3). Only the last account to leave empties the
 * whole browser as described above, and only then does the final pass check all of it.
 *
 * The same wipe runs when the server ends the session, and when this browser is removed from
 * the account's Devices list elsewhere (`deviceRemoval.ts`) — locked or not, open or closed.
 */

export type WipeStepId = "session" | "messages" | "media" | "keys" | "settings" | "verify";

export const WIPE_STEPS: readonly WipeStepId[] = [
  "session",
  "messages",
  "media",
  "keys",
  "settings",
  "verify",
];

/** Something `verify` found, and the step that should have removed it. */
export type Leftover = { step: "messages" | "media" | "keys" | "settings"; label: string };

export type StepResult = {
  /** Items this step removed: message bodies and previews, media files, keys, settings. */
  removed: number;
  /** Session step: the server could not be reached, so only this browser dropped the token. */
  offline?: boolean;
  /** Verify step: what is still here. Empty means nothing of the account is left. */
  leftovers?: Leftover[];
};

/** What was stored when the wipe began — the numbers the dialog reports. */
export type WipeInventory = { messages: number; media: number; keys: number; settings: number };

/** An older build's marker, for the whole browser. Each account's own is `WIPE_PENDING_NAME`. */
const PENDING_KEY = "shroud.wipe-pending";
const MESSAGE_PREFIXES = ["shroud.pt.", "shroud.preview."];
const KEY_PREFIXES = [
  "shroud.identity.",
  "shroud.ratchet.",
  // Per-sender untagged-box watermarks, vault-sealed. Nothing writes them since untagged boxes
  // are refused outright, but a browser that ran an older build keeps them until it logs out.
  "shroud.boxauth.",
  "shroud.vault.",
  "shroud.token.",
  // The token's hash the lock screen asks `session-status` with (`deviceRemoval.ts`).
  "shroud.token-hash",
  "shroud.pin.",
];
/** Left behind by a session: on their own they say someone used this browser. */
const ACCOUNT_PREFIXES = [
  ...MESSAGE_PREFIXES,
  ...KEY_PREFIXES,
  "shroud.device-anchor",
  "shroud.contact-names.",
  "transcription.languageStats",
];
const SESSION_KEY = "shroud.session";

/** What a key is, whether namespaced (`shroud.a.<U>.…`) or under its legacy name. */
function logicalOf(key: string): string {
  return parseAccountKey(key)?.logicalName ?? key;
}

/** A wipe marker, the browser's or an account's: removed last, once `verify` finds nothing else. */
export { isPreservedStorageKey };
/** transformers.js keeps the Whisper weights here. */
const KEPT_CACHES = new Set(["transformers-cache"]);
const SERVER_TIMEOUT_MS = 4000;
const DB_DELETE_TIMEOUT_MS = 2500;
const CHANNEL = "shroud.device-wipe";

type KeyStore = Pick<Storage, "length" | "key" | "getItem" | "removeItem">;

/** Every key in a storage area, read before removing any (removal reindexes). */
export function storageKeys(store: KeyStore): string[] {
  const keys: string[] = [];
  for (let i = 0; i < store.length; i++) {
    const key = store.key(i);
    if (key !== null) keys.push(key);
  }
  return keys;
}

const hasPrefix = (key: string, prefixes: string[]) => prefixes.some((p) => key.startsWith(p));

export function isMessageKey(key: string): boolean {
  return hasPrefix(logicalOf(key), MESSAGE_PREFIXES);
}

export function isKeyMaterialKey(key: string): boolean {
  return hasPrefix(logicalOf(key), KEY_PREFIXES);
}

/** Any account item, namespaced or legacy, including the clear facts kept beside it. */
function isAccountKey(key: string): boolean {
  return parseAccountKey(key) !== null || hasPrefix(key, ACCOUNT_PREFIXES);
}

/** Whether a key is `userId`'s: in its namespace, or under a legacy name that carries its id. */
function belongsTo(key: string, userId: string): boolean {
  return parseAccountKey(key)?.userId === userId || parseLegacyName(key)?.userId === userId;
}

/**
 * The browser's own items: the session pointer and preferences. Not an account's item, legacy or
 * namespaced, not a legacy single slot an older build left (whoever's it is), not the pool, not a
 * marker.
 */
function isBrowserItem(key: string): boolean {
  if (isAccountKey(key) || isPreservedStorageKey(key)) return false;
  return key !== LEGACY_POOL_KEY && key !== AWAITING_PHRASE_KEY;
}

/** Removes the matching keys and returns how many there were. */
export function removeKeys(store: KeyStore, match: (key: string) => boolean): number {
  let removed = 0;
  for (const key of storageKeys(store)) {
    if (!match(key)) continue;
    try {
      store.removeItem(key);
      removed++;
    } catch {
      /* the verify step reports it */
    }
  }
  return removed;
}

/**
 * Account data with no session to go with it, and nothing else in the browser to keep: a logout
 * from before this code existed, or a wipe that never finished. Either way it belongs to nobody
 * who is signed in, and the whole browser is swept, as it always was. Sealed chats that wait for
 * their phrase (`awaitingPhrase.ts`), accounts signed in but not open (`accountSwitch.ts`) and a
 * legacy pool waiting for its accounts are not that, unless a wipe had already started.
 */
export function hasOrphanedAccountData(store: KeyStore): boolean {
  const keys = storageKeys(store);
  // A wipe drops the token before it writes its marker, so a session here is a newer sign-in
  // and nothing on this page belongs to anyone else.
  if (keys.includes(SESSION_KEY)) return false;
  if (keys.includes(PENDING_KEY)) return true;
  if (keptAccounts(store).length > 0 || keys.includes(LEGACY_POOL_KEY)) return false;
  if (signedInHere(store).length > 0) return false;
  return keys.some(isAccountKey);
}

/**
 * Accounts with no session and no mark while another account is kept or signed in: leftovers of a
 * sign-out without a vault, or sealed items nothing can open. They are erased one account at a
 * time; the kept and signed-in accounts, the legacy pool and the browser's own items stay.
 */
export function leftoverAccounts(store: KeyStore): string[] {
  const keys = storageKeys(store);
  if (keys.includes(SESSION_KEY) || keys.includes(PENDING_KEY)) return [];
  const stay = [...keptAccounts(store), ...signedInHere(store)];
  if (stay.length === 0 && !keys.includes(LEGACY_POOL_KEY)) return [];
  return storedAccounts(store).filter((userId) => !stay.includes(userId));
}

/** What `verify` found in local storage besides the markers; `match` narrows it to one account. */
export function describeStoredLeftovers(store: KeyStore, match: (key: string) => boolean = () => true): Leftover[] {
  const keys = storageKeys(store).filter((key) => !isPreservedStorageKey(key) && match(key));
  const found: Leftover[] = [];
  if (keys.some(isMessageKey)) found.push({ step: "messages", label: "messages" });
  if (keys.some(isKeyMaterialKey)) found.push({ step: "keys", label: "encryption keys" });
  if (keys.some((key) => !isMessageKey(key) && !isKeyMaterialKey(key))) {
    found.push({ step: "settings", label: "settings" });
  }
  return found;
}

/* --- IndexedDB and Cache Storage --------------------------------------------------------- */

async function databaseNames(): Promise<string[] | null> {
  if (typeof indexedDB === "undefined") return [];
  if (typeof indexedDB.databases !== "function") return null;
  try {
    const list = await indexedDB.databases();
    return list.map((db) => db.name).filter((name): name is string => Boolean(name));
  } catch {
    return null;
  }
}

/**
 * Each account's media database (`shroud-media.<user id>`) and the legacy shared one. Where
 * `indexedDB.databases()` is missing, the accounts are read from local storage, so they are noted
 * before a wipe empties it.
 */
const mediaDatabases = new Set<string>([MEDIA_DB_NAME]);

function noteMediaDatabases(): void {
  try {
    const session = sessionUserId(localStorage);
    for (const userId of [...storedAccounts(localStorage), ...(session ? [session] : [])]) {
      mediaDatabases.add(mediaDbName(userId));
    }
  } catch {
    /* storage unavailable */
  }
}

async function countMediaFiles(): Promise<number> {
  noteMediaDatabases();
  const names = await databaseNames();
  const media = [...mediaDatabases].filter((name) => names === null || names.includes(name));
  for (const name of names ?? []) {
    if (mediaDbOwner(name) && !media.includes(name)) media.push(name);
  }
  const counts = await Promise.all(media.map(countFiles));
  return counts.reduce((sum, n) => sum + n, 0);
}

function countFiles(dbName: string): Promise<number> {
  return new Promise((resolve) => {
    let db: IDBDatabase | null = null;
    const done = (count: number) => {
      db?.close();
      resolve(count);
    };
    try {
      const req = indexedDB.open(dbName);
      req.onerror = () => done(0);
      req.onsuccess = () => {
        db = req.result;
        const stores = [...db.objectStoreNames];
        if (stores.length === 0) return done(0);
        const tx = db.transaction(stores, "readonly");
        let total = 0;
        for (const name of stores) {
          const count = tx.objectStore(name).count();
          count.onsuccess = () => {
            total += count.result;
          };
        }
        tx.oncomplete = () => done(total);
        tx.onerror = () => done(total);
      };
    } catch {
      done(0);
    }
  });
}

/** Deletes that did not complete — what `verify` reports where `indexedDB.databases()` is missing. */
const undeleted = new Set<string>();

function deleteDatabase(name: string): Promise<boolean> {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (ok: boolean) => {
      if (settled) return;
      settled = true;
      window.clearTimeout(timer);
      resolve(ok);
    };
    // "blocked" is not failure: the delete lands once the last connection closes. Give other
    // tabs a moment to let go, then report it rather than wait forever.
    const timer = window.setTimeout(() => finish(false), DB_DELETE_TIMEOUT_MS);
    try {
      const req = indexedDB.deleteDatabase(name);
      req.onsuccess = () => finish(true);
      req.onerror = () => finish(false);
    } catch {
      finish(false);
    }
  });
}

async function deleteAllDatabases(): Promise<void> {
  await closeMediaDb();
  // `databases()` is missing or blocked in some private-mode browsers and returns null.
  // `new Set(null)` throws, which used to stick the wipe on this step forever.
  noteMediaDatabases();
  const names = new Set([...((await databaseNames()) ?? []), ...mediaDatabases]);
  await Promise.all(
    [...names].map(async (name) => {
      if (await deleteDatabase(name)) undeleted.delete(name);
      else undeleted.add(name);
    }),
  );
}

/** Media files of one account, without opening (and so creating) a database that is not there. */
async function countAccountMedia(userId: string): Promise<number> {
  const name = mediaDbName(userId);
  const names = await databaseNames();
  if (names !== null && !names.includes(name)) return 0;
  return countFiles(name);
}

async function deleteMediaDatabase(name: string): Promise<void> {
  if (typeof indexedDB === "undefined") return;
  if (await deleteDatabase(name)) undeleted.delete(name);
  else undeleted.add(name);
}

async function deleteCaches(): Promise<void> {
  if (typeof caches === "undefined") return;
  try {
    const names = await caches.keys();
    await Promise.all(names.filter((name) => !KEPT_CACHES.has(name)).map((name) => caches.delete(name)));
  } catch {
    /* the verify step reports it */
  }
}

function expireCookies(): void {
  for (const pair of document.cookie.split(";")) {
    const name = pair.split("=")[0]?.trim();
    if (name) document.cookie = `${name}=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/`;
  }
}

/* --- other tabs --------------------------------------------------------------------------- */

let channel: BroadcastChannel | null | undefined;

function wipeChannel(): BroadcastChannel | null {
  if (channel === undefined) {
    channel = typeof BroadcastChannel === "undefined" ? null : new BroadcastChannel(CHANNEL);
  }
  return channel;
}

/**
 * Other Shroud tabs follow a logout at once: they stop writing and reload onto the welcome
 * screen, dropping their decrypted state, instead of refilling stores that are being emptied.
 */
export function followWipesInOtherTabs(): void {
  const ch = wipeChannel();
  if (!ch) return;
  ch.onmessage = (event: MessageEvent) => {
    // The tab running the wipe is sealed already and must not reload itself mid-animation.
    if (event.data !== "wipe" || storageSealed()) return;
    // A real logout removed the session before it said so. With the session still here, the
    // message is the migration telling tabs of an older build to leave (plan §5.7).
    try {
      if (localStorage.getItem(SESSION_KEY) !== null) return;
    } catch {
      /* unreadable: follow, as before */
    }
    sealStorage();
    window.location.replace("/");
  };
}

/* --- the wipe ------------------------------------------------------------------------------ */

/** Which account a wipe is for, and how much of the browser goes with it (plan §4.3). */
export type WipeScope = {
  userId: string;
  /** This tab is signed in as `userId`: the tab is sealed, the session ends, and the browser items go. */
  current: boolean;
  /** No other account stays in the browser: everything goes, as before accounts were kept apart. */
  last: boolean;
};

export function wipeScope(userId: string, current: boolean): WipeScope {
  const id = userId.toLowerCase();
  return { userId: id, current, last: othersHere(id).length === 0 };
}

/** The keys a wipe of this scope removes in its steps: all of them for the last account. */
function inScope(scope: WipeScope): (key: string) => boolean {
  if (scope.last) return () => true;
  return (key) => belongsTo(key, scope.userId) || (scope.current && isBrowserItem(key));
}

function markerKey(userId: string): string {
  return accountKey(userId, WIPE_PENDING_NAME);
}

/** Written as a wipe begins. `current`: the account was signed in, so the browser items go too. */
type Marker = { at: number; current: boolean };

function readMarker(userId: string): Marker | null {
  try {
    const raw = localStorage.getItem(markerKey(userId));
    if (raw === null) return null;
    const parsed = JSON.parse(raw) as Partial<Marker>;
    return { at: Number(parsed.at) || 0, current: parsed.current === true };
  } catch {
    return { at: 0, current: false };
  }
}

/**
 * First thing a wipe does, before any step: stop this tab writing, drop the session token, leave
 * the marker that makes the next load finish the job, count what is here, tell the other tabs.
 * The token goes first, so a tab closed from here on can never come back signed in. A wipe of an
 * account that is not signed in here (`current` false) touches neither this tab nor the session.
 */
export async function beginWipe(scope: WipeScope): Promise<WipeInventory> {
  const me = scope.userId;
  noteMediaDatabases();
  if (scope.current) {
    sealStorage();
    forgetPeerKeyCache();
    closeVault();
  }
  removeKeys(localStorage, (key) => {
    if (scope.current && (key === SESSION_KEY || key === "shroud.last-active")) return true;
    if (key === AWAITING_PHRASE_KEY) return scope.last || localStorage.getItem(key) === me;
    if (!belongsTo(key, me)) return false;
    const name = logicalOf(key);
    return name === TOKEN_HASH_NAME || name === KEPT_NAME || name.startsWith("shroud.token.");
  });
  if (scope.current || scope.last) {
    try {
      sessionStorage.clear();
    } catch {
      /* nothing to clear */
    }
  }
  try {
    localStorage.setItem(markerKey(me), JSON.stringify({ at: Date.now(), current: scope.current } satisfies Marker));
  } catch {
    /* storage unavailable: nothing can be left in it either */
  }
  const keys = storageKeys(localStorage).filter((key) => !isPreservedStorageKey(key) && inScope(scope)(key));
  const inventory: WipeInventory = {
    messages: keys.filter(isMessageKey).length,
    keys: keys.filter(isKeyMaterialKey).length,
    settings: keys.filter((key) => !isMessageKey(key) && !isKeyMaterialKey(key)).length,
    media: scope.last ? await countMediaFiles() : await countAccountMedia(me),
  };
  // The session is gone, so every other tab of this browser follows. A kept account's wipe
  // changes nothing another tab shows, and says nothing.
  if (scope.current) wipeChannel()?.postMessage("wipe");
  return inventory;
}

async function endServerSession(token: string | null): Promise<boolean> {
  if (!token) return false;
  let timer = 0;
  try {
    await Promise.race([
      api.logout(token),
      new Promise((_, reject) => {
        timer = window.setTimeout(() => reject(new ApiError("timeout", "", 0)), SERVER_TIMEOUT_MS);
      }),
    ]);
    return false;
  } catch (err) {
    // 401: the session was already over. Only an unreachable server leaves it alive there.
    return !(err instanceof ApiError && err.status !== 0);
  } finally {
    window.clearTimeout(timer);
  }
}

/** Runs one step. Every step is safe to repeat; `verify` repeats the others once if needed. */
export async function runWipeStep(
  step: WipeStepId,
  opts: { scope: WipeScope; token: string | null; inventory: WipeInventory },
): Promise<StepResult> {
  const { scope } = opts;
  const mine = inScope(scope);
  switch (step) {
    case "session": {
      // The token already left this browser in `beginWipe`; this ends it on the server too.
      const offline = scope.current ? await endServerSession(opts.token) : false;
      return { removed: scope.current ? 1 : 0, offline };
    }
    case "messages":
      removeKeys(localStorage, (key) => mine(key) && isMessageKey(key));
      return { removed: opts.inventory.messages };
    case "media":
      if (scope.last) {
        await deleteAllDatabases();
        await deleteCaches();
      } else {
        // This tab's connection is the one to that database only if it was signed in as it.
        if (scope.current) await closeMediaDb();
        await deleteMediaDatabase(mediaDbName(scope.userId));
      }
      return { removed: opts.inventory.media };
    case "keys":
      removeKeys(localStorage, (key) => mine(key) && isKeyMaterialKey(key));
      return { removed: opts.inventory.keys };
    case "settings":
      removeKeys(localStorage, (key) => mine(key) && !isPreservedStorageKey(key));
      // The legacy pool goes with its last candidate, and the legacy media database with it.
      if (!scope.last && leaveLegacyPool(scope.userId)) await deleteMediaDatabase(MEDIA_DB_NAME);
      if (scope.current || scope.last) {
        try {
          sessionStorage.clear();
        } catch {
          /* nothing to clear */
        }
      }
      if (scope.last) {
        expireCookies();
        // The server forgot the subscription at logout; this browser forgets it too.
        await forgetPushRegistration();
      } else if (scope.current) {
        // Another account keeps the worker and its subscription; only what is on screen goes,
        // and the worker no longer counts this account as signed in.
        await closeShownNotifications();
        await mirrorSignedIn();
      }
      return { removed: opts.inventory.settings };
    case "verify": {
      let leftovers = await findLeftovers(scope);
      if (leftovers.length > 0) {
        for (const again of ["messages", "media", "keys", "settings"] as const) {
          await runWipeStep(again, opts);
        }
        leftovers = await findLeftovers(scope);
      }
      if (leftovers.length === 0) {
        removeKeys(localStorage, (key) => key === markerKey(scope.userId) || (scope.last && isPreservedStorageKey(key)));
        // The worker's removal marker for this account has done its job (the last account's
        // wipe deleted the whole cache in its media step).
        if (!scope.last) await clearRemovalMarker(scope.userId);
      }
      return { removed: 0, leftovers };
    }
  }
}

/**
 * Everything that would contradict "nothing of the account is left" (plan §6.5). Without a scope,
 * or for the last account, that is the whole browser, as before accounts were kept apart.
 */
export async function findLeftovers(scope?: WipeScope): Promise<Leftover[]> {
  if (scope && !scope.last) return findAccountLeftovers(scope);
  const found = describeStoredLeftovers(localStorage);
  try {
    if (sessionStorage.length > 0 && !found.some((l) => l.step === "settings")) {
      found.push({ step: "settings", label: "settings" });
    }
  } catch {
    /* unavailable, so empty */
  }
  const names = await databaseNames();
  if ((names ?? [...undeleted]).length > 0) {
    found.push({ step: "media", label: "cached media (close other Shroud tabs)" });
  }
  if (typeof caches !== "undefined") {
    try {
      if ((await caches.keys()).some((name) => !KEPT_CACHES.has(name))) {
        found.push({ step: "media", label: "offline cache" });
      }
    } catch {
      /* unavailable, so empty */
    }
  }
  if (document.cookie.trim() !== "") found.push({ step: "settings", label: "cookies" });
  if (await hasPushRegistration()) found.push({ step: "settings", label: "notifications" });
  return found;
}

async function findAccountLeftovers(scope: WipeScope): Promise<Leftover[]> {
  const found = describeStoredLeftovers(localStorage, inScope(scope));
  const settings = () => {
    if (!found.some((l) => l.step === "settings")) found.push({ step: "settings", label: "settings" });
  };
  if (sessionUserId(localStorage) === scope.userId) settings();
  if (scope.current) {
    try {
      if (sessionStorage.length > 0) settings();
    } catch {
      /* unavailable, so empty */
    }
  }
  const name = mediaDbName(scope.userId);
  const names = await databaseNames();
  if (names === null ? undeleted.has(name) : names.includes(name)) {
    found.push({ step: "media", label: "cached media (close other Shroud tabs)" });
  }
  return found;
}

/**
 * Wipes an account nobody is looking at: a kept account that was removed on another device. No
 * dialog, and nothing of the signed-in account or this tab is touched. Returns what is still here.
 */
export function wipeAccountQuietly(userId: string): Promise<Leftover[]> {
  const id = userId.toLowerCase();
  if (sessionUserId(localStorage) === id) return Promise.reject(new Error("signed in here: the wipe dialog runs instead"));
  // One at a time per account: a load that stops waiting, and the probe after it, may both ask.
  const running = quietWipes.get(id);
  if (running) return running;
  const wipe = runQuietWipe(id).finally(() => quietWipes.delete(id));
  quietWipes.set(id, wipe);
  return wipe;
}

const quietWipes = new Map<string, Promise<Leftover[]>>();

async function runQuietWipe(id: string): Promise<Leftover[]> {
  const scope = wipeScope(id, false);
  const inventory = await beginWipe(scope);
  let leftovers: Leftover[] = [];
  for (const step of WIPE_STEPS) {
    const result = await runWipeStep(step, { scope, token: null, inventory });
    leftovers = result.leftovers ?? leftovers;
  }
  return leftovers;
}

/** Accounts whose wipe began and was not verified (the tab closed). */
function interruptedWipes(): string[] {
  const users: string[] = [];
  for (const key of storageKeys(localStorage)) {
    const parsed = key.startsWith(ACCOUNT_PREFIX) ? parseAccountKey(key) : null;
    if (parsed?.userId && parsed.logicalName === WIPE_PENDING_NAME) users.push(parsed.userId);
  }
  return users;
}

const NOTHING: WipeInventory = { messages: 0, media: 0, keys: 0, settings: 0 };

/**
 * Finishes one account's interrupted wipe: its keys go at once, so the first render does not see
 * them, the rest after. A login since then, as another account, does not stop it; a login as the
 * same account does, as it always did, and the marker stays until that account's next wipe.
 */
function resumeWipe(userId: string): Promise<void> | null {
  const session = sessionUserId(localStorage);
  if (session === userId) return null;
  const marker = readMarker(userId);
  // Signed in when it began: the browser items were its own, unless someone signed in since.
  const scope: WipeScope = { userId, current: Boolean(marker?.current) && session === null, last: othersHere(userId).length === 0 };
  removeKeys(localStorage, (key) => inScope(scope)(key) && !isPreservedStorageKey(key));
  return (async () => {
    for (const step of ["media", "settings", "verify"] as const) {
      await runWipeStep(step, { scope, token: null, inventory: NOTHING });
    }
  })().catch(() => undefined);
}

/**
 * Called before the app reads anything (session, theme). Finishes a wipe that was cut off, and
 * clears account data a past logout left behind. A signed-in browser is never touched, nor are
 * sealed chats waiting for their phrase, and storage is not sealed: nothing is running yet, and
 * the next login has to be able to write.
 */
export function finishWipeOnLoad(): Promise<void> | null {
  try {
    if (!hasOrphanedAccountData(localStorage)) {
      // Beside a session or a kept account: one account at a time. An interrupted wipe is
      // finished for its account; the accounts nobody keeps go, with their media databases.
      const wiping = interruptedWipes();
      const finishing = wiping.map(resumeWipe).filter((run): run is Promise<void> => run !== null);
      for (const userId of leftoverAccounts(localStorage)) {
        if (wiping.includes(userId)) continue;
        removeKeys(localStorage, (key) => key.startsWith(`${ACCOUNT_PREFIX}${userId}.`));
        if (typeof indexedDB !== "undefined") void deleteDatabase(mediaDbName(userId));
      }
      return finishing.length > 0 ? Promise.all(finishing).then(() => undefined) : null;
    }
    // Read before the sweep below empties local storage: which accounts have a media database.
    noteMediaDatabases();
    // Synchronous, so the first render already sees an empty store.
    removeKeys(localStorage, (key) => !isPreservedStorageKey(key));
    sessionStorage.clear();
  } catch {
    return null;
  }
  return (async () => {
    // A login that lands while this is still deleting is a new session. Stop, and leave its
    // stores alone — the marker stays until the next wipe, which is harmless beside a token.
    const signedInAgain = () => {
      try {
        return localStorage.getItem(SESSION_KEY) !== null;
      } catch {
        return false;
      }
    };
    if (signedInAgain()) return;
    await deleteAllDatabases();
    if (signedInAgain()) return;
    await deleteCaches();
    if (signedInAgain()) return;
    expireCookies();
    await forgetPushRegistration();
    if (signedInAgain()) return;
    if ((await findLeftovers()).length === 0) {
      removeKeys(localStorage, isPreservedStorageKey);
    }
  })();
}
