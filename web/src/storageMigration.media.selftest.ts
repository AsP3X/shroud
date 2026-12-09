/**
 * The media database per account and its migration (docs/web-account-storage-plan.md §5.5,
 * step 3b). The legacy database is the one the `f8f72206` build wrote, entries and bytes taken
 * from the fixtures, so the test proves that its sealed media still opens after the move.
 */
import "fake-indexeddb/auto";
import fixtures from "./storageMigration.fixtures.json";

Object.defineProperty(globalThis, "window", { value: globalThis, configurable: true });
Object.defineProperty(globalThis, "document", { value: { cookie: "" }, configurable: true });

const { mediaDbName } = await import("./accountStorage");
const { b64ToBytes } = await import("./crypto/bytes");
const media = await import("./crypto/mediaCache");
const vault = await import("./crypto/vault");
const { finishWipeOnLoad } = await import("./deviceWipe");
const { claimLegacyMedia, migrateLegacyMedia, migrateMediaOnLoad, migrateOnLoad } = await import("./storageMigration");
const { sealStorage } = await import("./storageSeal");

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

type Account = { pin: string; pepper: string; media: Record<string, string> };
type Fixture = { storage: [string, string][]; media: [string, string][]; accounts: Record<string, Account> };
const FIXTURES = fixtures as unknown as Record<string, Fixture>;
const A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const LEGACY = "shroud-media";
const CLEAR_ENTRY = "99999999-9999-4999-8999-999999999999";
const text = (bytes: Uint8Array | null) => (bytes ? new TextDecoder().decode(bytes) : null);

function request<T>(req: IDBRequest<T>): Promise<T> {
  return new Promise((resolve, reject) => {
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

function openDb(name: string, create = false): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(name, 1);
    req.onupgradeneeded = () => {
      if (!create) throw new Error(`${name} does not exist`);
      req.result.createObjectStore("blobs");
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

const databases = async () => (await indexedDB.databases()).map((db) => db.name!).sort();

/** Key → sealed bytes (base64) of one database, or null when it does not exist. */
async function dump(name: string): Promise<Map<string, string> | null> {
  if (!(await databases()).includes(name)) return null;
  const db = await openDb(name);
  const store = db.transaction("blobs", "readonly").objectStore("blobs");
  const [keys, values] = await Promise.all([request(store.getAllKeys()), request(store.getAll())]);
  db.close();
  const b64 = (value: unknown) => Buffer.from(value as ArrayBuffer).toString("base64");
  return new Map(keys.map((key, i) => [String(key), b64(values[i])]));
}

async function load(name: string): Promise<Fixture> {
  vault.closeVault();
  await media.closeMediaDb();
  for (const db of await databases()) await request(indexedDB.deleteDatabase(db));
  localStorage.clear();
  const fx = FIXTURES[name];
  for (const [key, value] of fx.storage) localStorage.setItem(key, value);
  const db = await openDb(LEGACY, true);
  const tx = db.transaction("blobs", "readwrite");
  for (const [key, value] of fx.media) tx.objectStore("blobs").put(b64ToBytes(value).slice().buffer, key);
  await new Promise((resolve) => (tx.oncomplete = resolve));
  db.close();
  migrateOnLoad();
  return fx;
}

async function openWithPin(user: string, account: Account): Promise<void> {
  const guard = vault.vaultPinGuard(user)!;
  const secrets = await vault.derivePinSecrets(account.pin, guard.salt, guard.iter);
  check(vault.openVaultWithPin(user, { secrets, pepper: b64ToBytes(account.pepper), guardId: guard.guardId }), `${user} opens`);
}

/** Every media item of the account opens, read through the cache as the app reads it. */
async function allOpen(account: Account, label: string): Promise<void> {
  for (const [id, body] of Object.entries(account.media)) {
    check(text(await media.loadMediaBlob(id)) === body, `${label}: ${id} opens`);
    check(await media.hasMediaBlob(id), `${label}: ${id} is there`);
  }
}

const sealedOf = (fx: Fixture) => fx.media.filter(([key]) => key.startsWith("m."));

/* --- nothing to move: the legacy database is never created --------------------------------- */

{
  const fx = await load("signed-in");
  await request(indexedDB.deleteDatabase(LEGACY));
  await media.closeMediaDb();
  await openWithPin(A, fx.accounts[A]);
  check((await media.loadMediaBlob("no-such-id")) === null, "a miss is a miss");
  check(!(await databases()).includes(LEGACY), "looking for legacy media does not create its database");
}

/* --- one vault: everything moves on load, while locked --------------------------------------- */

{
  const fx = await load("signed-in");
  await migrateMediaOnLoad();
  const own = await dump(mediaDbName(A));
  check(own !== null && own.size === sealedOf(fx).length, "every sealed entry is in A's database");
  for (const [key, value] of sealedOf(fx)) check(own!.get(key) === value, "with the same key and bytes");
  check([...(await dump(LEGACY))!.keys()].join() === CLEAR_ENTRY, "the clear entry waits for an unlock");
  await openWithPin(A, fx.accounts[A]);
  await allOpen(fx.accounts[A], "after the move");
  await claimLegacyMedia(A);
  check(!(await databases()).includes(LEGACY), "the unlock drops the clear entry and the emptied database");
  await allOpen(fx.accounts[A], "after the legacy database went");
}

/* --- kept, then signed in with the phrase: the same, for a kept account ----------------------- */

{
  const fx = await load("kept");
  await migrateMediaOnLoad();
  check((await dump(mediaDbName(A)))!.size === sealedOf(fx).length, "a kept account's media moves too");
}

/* --- two vaults: each unlock takes what opens with its key ------------------------------------ */

for (const name of ["kept-then-b", "mixed-no-note"]) {
  const fx = await load(name);
  await migrateMediaOnLoad();
  check((await dump(LEGACY))!.size === fx.media.length, `${name}: with two vaults nothing moves without a key`);

  await openWithPin(B, fx.accounts[B]);
  await claimLegacyMedia(B);
  check((await dump(mediaDbName(B)))!.size === Object.keys(fx.accounts[B].media).length, `${name}: B took exactly its own`);
  check((await dump(LEGACY))!.size === Object.keys(fx.accounts[A].media).length, `${name}: A's wait, the clear one went`);
  await allOpen(fx.accounts[B], `${name}, B`);
  for (const id of Object.keys(fx.accounts[A].media)) check((await media.loadMediaBlob(id)) === null, `${name}: B cannot read A's`);

  // A reads before its claim ran: found in the legacy database, and moved on the way.
  vault.closeVault();
  await openWithPin(A, fx.accounts[A]);
  await allOpen(fx.accounts[A], `${name}, A read through`);
  await new Promise((resolve) => setTimeout(resolve, 50));
  check((await dump(mediaDbName(A)))!.size === Object.keys(fx.accounts[A].media).length, `${name}: the reads moved A's`);
  await claimLegacyMedia(A);
  check(!(await databases()).includes(LEGACY), `${name}: then the legacy database goes`);
  check((await dump(mediaDbName(B)))!.size === Object.keys(fx.accounts[B].media).length, `${name}: B's untouched`);
}

/* --- clear local cache, and a deleted message ------------------------------------------------- */

{
  const fx = await load("kept-then-b");
  await openWithPin(B, fx.accounts[B]);
  await claimLegacyMedia(B);
  vault.closeVault();
  await openWithPin(A, fx.accounts[A]);
  await claimLegacyMedia(A);
  const [first, second] = Object.keys(fx.accounts[A].media);
  await media.deleteMediaBlobs(first.replace(/^sealed:/, ""));
  check(!(await media.hasMediaBlob(first)) && (await media.hasMediaBlob(second)), "a deleted message's media goes");
  await media.clearMediaBlobs();
  check((await dump(mediaDbName(A)))!.size === 0, "A's clear empties A's database");
  check((await dump(mediaDbName(B)))!.size === Object.keys(fx.accounts[B].media).length, "and not B's (plan P8)");
}

{
  // A legacy copy of an entry that is deleted, or written again, does not survive it.
  const fx = await load("kept-then-b");
  await openWithPin(A, fx.accounts[A]);
  const [first, second] = Object.keys(fx.accounts[A].media);
  await media.deleteMediaBlobs(first.replace(/^sealed:/, ""));
  check((await media.loadMediaBlob(first)) === null, "deleted before its move: gone from the legacy database");
  await media.saveMediaBlob(second, new TextEncoder().encode("newer"));
  await claimLegacyMedia(A);
  check(text(await media.loadMediaBlob(second)) === "newer", "written before its move: the older copy cannot come back");
}

/* --- stopped part-way: an entry in both databases ---------------------------------------------- */

{
  const clean = await load("signed-in");
  await migrateMediaOnLoad();
  const whole = await dump(mediaDbName(A));

  await load("signed-in");
  const realDelete = IDBObjectStore.prototype.delete;
  IDBObjectStore.prototype.delete = function () {
    throw new Error("the tab was closed");
  };
  await migrateMediaOnLoad();
  IDBObjectStore.prototype.delete = realDelete;
  check((await dump(LEGACY))!.size === clean.media.length, "the put landed, the delete did not: both hold the entries");
  await media.closeMediaDb();
  await migrateMediaOnLoad();
  const after = await dump(mediaDbName(A));
  check(JSON.stringify([...after!].sort()) === JSON.stringify([...whole!].sort()), "the next load ends where a whole run does");
  check([...(await dump(LEGACY))!.keys()].join() === CLEAR_ENTRY, "each entry once");
}

/* --- out of space ------------------------------------------------------------------------------ */

{
  const fx = await load("signed-in");
  const realPut = IDBObjectStore.prototype.put;
  IDBObjectStore.prototype.put = function () {
    throw new DOMException("full", "QuotaExceededError");
  };
  const run = await migrateLegacyMedia(A);
  IDBObjectStore.prototype.put = realPut;
  check(run.moved === 0 && run.left === fx.media.length, "a full store moves nothing");
  check((await dump(LEGACY))!.size === fx.media.length, "and deletes nothing");
  await openWithPin(A, fx.accounts[A]);
  await allOpen(fx.accounts[A], "read where they are");
}

/* --- a leftover account's database goes with its namespace; a wipe takes every one ------------ */

{
  const fx = await load("kept-then-b");
  await openWithPin(B, fx.accounts[B]);
  await claimLegacyMedia(B);
  vault.closeVault();
  await media.closeMediaDb();
  // B signed out without being kept, and its vault went: what is left of it is a leftover.
  for (const key of Object.keys(localStorage)) {
    if (key === "shroud.session" || (key.startsWith(`shroud.a.${B}.`) && key.includes("vault"))) localStorage.removeItem(key);
  }
  check(finishWipeOnLoad() === null, "a leftover beside a kept account is no sweep");
  await new Promise((resolve) => setTimeout(resolve, 50));
  check(!(await databases()).includes(mediaDbName(B)), "B's media database goes with it");
  check((await databases()).includes(LEGACY), "A's media still waits for A");

  await openWithPin(A, fx.accounts[A]);
  await claimLegacyMedia(A);
  vault.closeVault();
  await media.closeMediaDb();
  localStorage.setItem("shroud.wipe-pending", "1");
  // As in browsers without `indexedDB.databases()`: the names come from local storage.
  const list = indexedDB.databases;
  Object.defineProperty(indexedDB, "databases", { value: undefined, configurable: true });
  await finishWipeOnLoad();
  Object.defineProperty(indexedDB, "databases", { value: list, configurable: true });
  check((await databases()).length === 0, "an interrupted wipe deletes every account's database");
}

/* --- a wipe in progress: nothing reopens a database -------------------------------------------- */

{
  const fx = await load("signed-in");
  await openWithPin(A, fx.accounts[A]);
  for (const db of await databases()) await request(indexedDB.deleteDatabase(db));
  sealStorage();
  await media.closeMediaDb();
  await media.loadMediaBlob(Object.keys(fx.accounts[A].media)[0]);
  await migrateMediaOnLoad();
  check((await databases()).length === 0, "sealed storage opens no database");
}

console.log("storage migration media selftest ok");
process.exit(0);
