import { LEGACY_MEDIA_DB, mediaDbName } from "../accountStorage";
import { storageSealed } from "../storageSeal";
import { isVaultName, isVaultOpen, onVaultOpen, openMedia, openVaultUser, sealMedia, vaultName } from "./vault";

/*
 * Voice notes, sealed photos and clips, and posters. Every entry is sealed again under the
 * vault's media key (vault.ts) and stored under a keyed hash of its id, so the database lists
 * neither message ids nor readable bytes. Locked, reads miss and writes are dropped.
 *
 * Each account has its own database, `shroud-media.<user id>` (docs/web-account-storage-plan.md
 * §3). A build from before that kept every account's entries in one database, `shroud-media`,
 * with the same keys and bytes. Its entries are moved over (`moveLegacyMedia`); until they are,
 * reads find an account's entry there too, and move it (plan §5.5).
 */
const NAME_PREFIX = "m.";

/** The shared database of the older builds. The wipe deletes it, whoever's entries it holds. */
export const MEDIA_DB_NAME = LEGACY_MEDIA_DB;
const STORE = "blobs";
const VERSION = 1;
/** Entries moved per transaction; a sealed video is up to 25 MB. */
const MOVE_BATCH = 4;

const connections = new Map<string, Promise<IDBDatabase>>();

function remember(name: string, db: IDBDatabase): IDBDatabase {
  const forget = () => {
    if (connections.get(name) === pending) connections.delete(name);
  };
  const pending = connections.get(name);
  db.onclose = forget;
  // Another tab is deleting the database (logout): let go, or its delete waits on us.
  db.onversionchange = () => {
    db.close();
    forget();
  };
  return db;
}

/** One account's database, created on first use. */
function accountDb(userId: string): Promise<IDBDatabase> {
  // Opening creates the database, so a read during a wipe would bring back the one it deleted.
  if (storageSealed()) return Promise.reject(new Error("storage sealed for a device wipe"));
  const name = mediaDbName(userId);
  const cached = connections.get(name);
  if (cached) return cached;
  const pending = new Promise<IDBDatabase>((resolve, reject) => {
    const req = indexedDB.open(name, VERSION);
    req.onupgradeneeded = () => {
      const db = req.result;
      if (!db.objectStoreNames.contains(STORE)) db.createObjectStore(STORE);
    };
    req.onsuccess = () => resolve(remember(name, req.result));
    req.onerror = () => {
      connections.delete(name);
      reject(req.error ?? new Error("indexedDB open failed"));
    };
  });
  connections.set(name, pending);
  return pending;
}

/** Set once this page found no legacy database, or deleted it. */
let legacyGone = false;

/**
 * The legacy database if it exists, never created: an open that would create it is aborted.
 * Null when it is missing or has no store (an empty one is deleted).
 */
async function legacyDb(): Promise<IDBDatabase | null> {
  if (legacyGone || storageSealed() || typeof indexedDB === "undefined") return null;
  const cached = connections.get(MEDIA_DB_NAME);
  const pending =
    cached ??
    new Promise<IDBDatabase>((resolve, reject) => {
      const req = indexedDB.open(MEDIA_DB_NAME);
      req.onupgradeneeded = () => {
        legacyGone = true;
        req.transaction?.abort();
      };
      req.onsuccess = () => resolve(remember(MEDIA_DB_NAME, req.result));
      req.onerror = () => reject(req.error ?? new Error("indexedDB open failed"));
    });
  if (!cached) connections.set(MEDIA_DB_NAME, pending);
  try {
    const db = await pending;
    if (db.objectStoreNames.contains(STORE)) return db;
    await deleteLegacyDb();
    return null;
  } catch {
    connections.delete(MEDIA_DB_NAME);
    return null;
  }
}

async function deleteLegacyDb(): Promise<void> {
  const pending = connections.get(MEDIA_DB_NAME);
  connections.delete(MEDIA_DB_NAME);
  try {
    (await pending)?.close();
  } catch {
    /* never opened */
  }
  await new Promise<void>((resolve) => {
    try {
      const req = indexedDB.deleteDatabase(MEDIA_DB_NAME);
      req.onsuccess = () => {
        legacyGone = true;
        resolve();
      };
      req.onerror = () => resolve();
      // An old tab still holds it: the delete lands once it lets go.
      req.onblocked = () => resolve();
    } catch {
      resolve();
    }
  });
}

function request<T>(req: IDBRequest<T>): Promise<T> {
  return new Promise((resolve, reject) => {
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

function completed(tx: IDBTransaction): Promise<void> {
  return new Promise((resolve, reject) => {
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error);
    tx.onabort = () => reject(tx.error ?? new Error("transaction aborted"));
  });
}

function asBytes(value: unknown): Uint8Array | null {
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (value instanceof Uint8Array) return value;
  return null;
}

function readRaw(db: IDBDatabase, name: string): Promise<unknown> {
  return request(db.transaction(STORE, "readonly").objectStore(STORE).get(name));
}

async function readEntry(db: IDBDatabase, name: string): Promise<Uint8Array | null> {
  return asBytes(await readRaw(db, name));
}

async function deleteEntries(db: IDBDatabase, names: readonly string[]): Promise<void> {
  const tx = db.transaction(STORE, "readwrite");
  const store = tx.objectStore(STORE);
  for (const entry of names) store.delete(entry);
  await completed(tx);
}

/** The entry key and the database of the open account; null while locked. */
function locate(messageId: string): { name: string; userId: string } | null {
  const userId = openVaultUser();
  const name = vaultName(NAME_PREFIX, messageId);
  return userId && name ? { name, userId } : null;
}

/**
 * Puts the legacy entries into the account's database, waits for that to complete, then deletes
 * them from the legacy one. Stopped in between, an entry is in both; the next move puts it again.
 */
async function moveEntries(legacy: IDBDatabase, userId: string, entries: [string, unknown][]): Promise<void> {
  if (entries.length === 0) return;
  const db = await accountDb(userId);
  const tx = db.transaction(STORE, "readwrite");
  const store = tx.objectStore(STORE);
  for (const [name, value] of entries) store.put(value, name);
  await completed(tx);
  await deleteEntries(
    legacy,
    entries.map(([name]) => name),
  );
}

/** A legacy entry of the open account, moved on the way (its name is a keyed hash under its key). */
async function readLegacy(name: string, userId: string): Promise<Uint8Array | null> {
  const legacy = await legacyDb();
  if (!legacy) return null;
  const value = await readRaw(legacy, name);
  const sealed = asBytes(value);
  if (sealed) void moveEntries(legacy, userId, [[name, value]]).catch(() => undefined);
  return sealed;
}

export async function loadMediaBlob(messageId: string): Promise<Uint8Array | null> {
  const where = locate(messageId);
  if (!where) return null;
  try {
    const sealed = (await readEntry(await accountDb(where.userId), where.name)) ?? (await readLegacy(where.name, where.userId));
    return sealed ? await openMedia(where.name, sealed) : null;
  } catch {
    return null;
  }
}

/** Whether anything is stored under this key, without reading it (a sealed video is up to 25 MB). */
export async function hasMediaBlob(messageId: string): Promise<boolean> {
  const where = locate(messageId);
  if (!where) return false;
  try {
    const count = (db: IDBDatabase) => request(db.transaction(STORE, "readonly").objectStore(STORE).count(where.name));
    if ((await count(await accountDb(where.userId))) > 0) return true;
    const legacy = await legacyDb();
    return legacy ? (await count(legacy)) > 0 : false;
  } catch {
    return false;
  }
}

export async function saveMediaBlob(messageId: string, data: Uint8Array): Promise<void> {
  const where = locate(messageId);
  if (!where) return;
  try {
    const sealed = await sealMedia(where.name, data);
    if (!sealed) return;
    const db = await accountDb(where.userId);
    const tx = db.transaction(STORE, "readwrite");
    tx.objectStore(STORE).put(sealed, where.name);
    await completed(tx);
    // An older copy left in the legacy database must not outlive this one.
    const legacy = await legacyDb();
    if (legacy) await deleteEntries(legacy, [where.name]);
  } catch {
    /* quota / private mode */
  }
}

/**
 * Drops everything cached for these messages: voice bytes (`<id>`), the sealed photo or clip
 * (`sealed:<id>`) and a video's poster (`poster:<id>`). Used when messages are deleted, so
 * nothing of them stays on this device — in the legacy database either. One transaction per
 * database however many there are.
 */
export async function deleteMediaBlobs(...messageIds: string[]): Promise<void> {
  const userId = openVaultUser();
  const names = messageIds.flatMap((messageId) => {
    const key = messageId.toLowerCase();
    return [key, `sealed:${key}`, `poster:${key}`].map((id) => vaultName(NAME_PREFIX, id));
  });
  if (!userId || names.length === 0 || names.some((name) => name === null)) return;
  try {
    await deleteEntries(await accountDb(userId), names as string[]);
    const legacy = await legacyDb();
    if (legacy) await deleteEntries(legacy, names as string[]);
  } catch {
    /* nothing stored, or storage unavailable */
  }
}

/** Closes this tab's connections, so deleting a database is not blocked by them. */
export async function closeMediaDb(): Promise<void> {
  const pending = [...connections.values()];
  connections.clear();
  legacyGone = false;
  for (const db of pending) {
    try {
      (await db).close();
    } catch {
      /* never opened */
    }
  }
}

// Another account's vault opened in this tab: its database is no business of this one.
onVaultOpen(() => {
  const keep = openVaultUser();
  for (const [name, pending] of connections) {
    if (name === MEDIA_DB_NAME || (keep && name === mediaDbName(keep))) continue;
    connections.delete(name);
    void pending.then((db) => db.close()).catch(() => undefined);
  }
});

/** Empties the open account's database ("Clear local cache"). Other accounts' media stays. */
export async function clearMediaBlobs(): Promise<void> {
  const userId = openVaultUser();
  if (!userId) return;
  try {
    const tx = (await accountDb(userId)).transaction(STORE, "readwrite");
    tx.objectStore(STORE).clear();
    await completed(tx);
  } catch {
    /* ignore */
  }
}

/**
 * Deletes every legacy entry not stored under a vault name: media cached before the vault
 * existed, in the clear under its message id. It is a cache — photos, clips and voice notes
 * download again, and posters are redrawn — so dropping it beats keeping plaintext around.
 * Only the legacy database can hold such entries. It is deleted once empty.
 */
export async function dropUnsealedMediaBlobs(): Promise<void> {
  try {
    const legacy = await legacyDb();
    if (!legacy) return;
    const keys = await request(legacy.transaction(STORE, "readonly").objectStore(STORE).getAllKeys());
    const clear = keys.filter((key): key is string => typeof key !== "string" || !isVaultName(NAME_PREFIX, key)) as string[];
    if (clear.length > 0) await deleteEntries(legacy, clear);
    if (keys.length === clear.length) await deleteLegacyDb();
  } catch {
    /* nothing stored, or storage unavailable */
  }
}

/**
 * Moves the legacy database's entries into `userId`'s (plan §5.5). `"all"`: every sealed entry,
 * no key needed — for a browser with only this account's vault, where nothing else can open
 * them. `"opens-with-key"`: only the entries that open with the open vault of `userId`. Clear
 * pre-vault entries stay for `dropUnsealedMediaBlobs`. The legacy database is deleted once empty.
 * A batch that fails (quota) stays where it is, and the next run tries again.
 */
export async function moveLegacyMedia(userId: string, mode: "all" | "opens-with-key"): Promise<{ moved: number; left: number }> {
  let moved = 0;
  let left = 0;
  const legacy = await legacyDb();
  if (!legacy) return { moved, left };
  try {
    const keys = await request(legacy.transaction(STORE, "readonly").objectStore(STORE).getAllKeys());
    const sealed = keys.filter((key): key is string => typeof key === "string" && isVaultName(NAME_PREFIX, key));
    left = keys.length - sealed.length;
    for (let i = 0; i < sealed.length; i += MOVE_BATCH) {
      const batch = sealed.slice(i, i + MOVE_BATCH);
      if (storageSealed() || (mode === "opens-with-key" && !isVaultOpen(userId))) {
        left += sealed.length - i;
        break;
      }
      const tx = legacy.transaction(STORE, "readonly");
      const store = tx.objectStore(STORE);
      const values = await Promise.all(batch.map((name) => request(store.get(name))));
      const entries: [string, unknown][] = [];
      for (const [n, name] of batch.entries()) {
        const bytes = asBytes(values[n]);
        if (!bytes) continue;
        if (mode === "opens-with-key" && (await openMedia(name, bytes)) === null) continue;
        entries.push([name, values[n]]);
      }
      // Tried with another account's key, if one opened meanwhile: try again on its next run.
      if (mode === "opens-with-key" && !isVaultOpen(userId)) {
        left += sealed.length - i;
        break;
      }
      try {
        await moveEntries(legacy, userId, entries);
        moved += entries.length;
        left += batch.length - entries.length;
      } catch {
        left += sealed.length - i;
        break;
      }
    }
    if (left === 0) await deleteLegacyDb();
  } catch {
    /* storage unavailable: the next run tries again */
  }
  return { moved, left };
}
