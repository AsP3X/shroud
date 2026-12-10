/**
 * Wiping one account (docs/web-account-storage-plan.md §4.3, §6.5, test matrix §10.6): a logout,
 * a session that ended or a removal erases that account and proves it, and another account kept
 * in the same browser survives. The last account to leave still empties the browser as before.
 */
import "fake-indexeddb/auto";

Object.defineProperty(globalThis, "window", { value: globalThis, configurable: true });
// Cookies the wipe expires; none are ever set here.
Object.defineProperty(globalThis, "document", {
  value: { get cookie() { return ""; }, set cookie(_: string) {} },
  configurable: true,
});

/** BroadcastChannel messages posted, by channel name. */
const posted: { channel: string; data: unknown }[] = [];
class FakeChannel {
  onmessage: ((event: { data: unknown }) => void) | null = null;
  constructor(readonly name: string) {}
  postMessage(data: unknown): void {
    posted.push({ channel: this.name, data });
  }
  close(): void {}
}
Object.defineProperty(globalThis, "BroadcastChannel", { value: FakeChannel, configurable: true });

/** Cache Storage: the Whisper weights, and the worker's removal markers (sw.js), by path. */
const cacheStore = new Map<string, Map<string, string>>();
Object.defineProperty(globalThis, "caches", {
  value: {
    keys: async () => [...cacheStore.keys()],
    has: async (name: string) => cacheStore.has(name),
    delete: async (name: string) => cacheStore.delete(name),
    open: async (name: string) => {
      if (!cacheStore.has(name)) cacheStore.set(name, new Map());
      const entries = cacheStore.get(name)!;
      return {
        keys: async () => [...entries.keys()].map((path) => ({ url: `https://shroud.test${path}` })),
        match: async (path: string) => (entries.has(path) ? new Response(entries.get(path)) : undefined),
        delete: async (path: string) => entries.delete(path),
        put: async (path: string, response: Response) => void entries.set(path, await response.text()),
      };
    },
  },
  configurable: true,
});
const MARKERS = "shroud.device-removed";
const WORKER_STATE = "shroud.worker-state";
const signedInEntry = () => cacheStore.get(WORKER_STATE)?.get("/signed-in") ?? null;
const markerPaths = () => [...(cacheStore.get(MARKERS)?.keys() ?? [])].sort().join();

/** The service worker registration: whether a wipe let it go, and what it closed. */
let registered = true;
let closedNotifications = 0;
const registration = {
  pushManager: { getSubscription: async () => null },
  getNotifications: async () => (registered ? [{ close: () => closedNotifications++ }] : []),
  unregister: async () => {
    registered = false;
    return true;
  },
};
Object.defineProperty(globalThis.navigator, "serviceWorker", {
  value: { getRegistrations: async () => (registered ? [registration] : []) },
  configurable: true,
});

const { accountKey, mediaDbName } = await import("./accountStorage");
const { keptAccounts } = await import("./awaitingPhrase");
const { clearCache, cacheStats, savePlaintext } = await import("./crypto/plaintextCache");
const media = await import("./crypto/mediaCache");
const vault = await import("./crypto/vault");
const wipe = await import("./deviceWipe");
const { storageSealed } = await import("./storageSeal");
const workerState = await import("./notifications/workerState");

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

const A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const C = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const P = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const hash = (n: number) => n.toString(16).padStart(64, "0");
const BROWSER = { "shroud.theme": "dark", "shroud.lock-on-hidden": "1", "shroud.username-kdf": "[]", "transcription.locale": "de" };

function request<T>(req: IDBRequest<T>): Promise<T> {
  return new Promise((resolve, reject) => {
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}
const databases = async () => (await indexedDB.databases()).map((db) => db.name!).sort();

async function mediaOf(userId: string, entries: number): Promise<void> {
  const db = await new Promise<IDBDatabase>((resolve, reject) => {
    const req = indexedDB.open(mediaDbName(userId), 1);
    req.onupgradeneeded = () => req.result.createObjectStore("blobs");
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
  const tx = db.transaction("blobs", "readwrite");
  for (let i = 0; i < entries; i++) tx.objectStore("blobs").put(new Uint8Array([i]).buffer, `m.${hash(i)}`);
  await new Promise((resolve) => (tx.oncomplete = resolve));
  db.close();
}

async function countIn(name: string): Promise<number> {
  if (!(await databases()).includes(name)) return -1;
  const db = await new Promise<IDBDatabase>((resolve) => {
    const req = indexedDB.open(name);
    req.onsuccess = () => resolve(req.result);
  });
  const n = await request(db.transaction("blobs", "readonly").objectStore("blobs").count());
  db.close();
  return n;
}

/** Every kind of item an account keeps, under its namespace. */
function seed(userId: string, opts: { kept?: boolean } = {}): void {
  const set = (name: string, value: string) => localStorage.setItem(accountKey(userId, name), value);
  set(`shroud.vault.${userId}`, '{"v":1}');
  set(`shroud.identity.${userId}`, "e1.sealed");
  set(`shroud.token.${userId}`, "e1.sealed");
  set(`shroud.contact-names.${userId}`, "e1.sealed");
  set(`shroud.pt.${hash(1)}`, "e1.sealed");
  set(`shroud.preview.${hash(2)}`, "e1.sealed");
  set(`shroud.ratchet.${hash(3)}`, "e1.sealed");
  set(`shroud.peer-key.${hash(4)}`, "e1.sealed");
  set("transcription.languageStats", "e1.sealed");
  set("shroud.token-hash", `hash-of-${userId}`);
  set("shroud.device-anchor", JSON.stringify({ username: userId.slice(0, 4), deviceId: "d" }));
  if (opts.kept) set("shroud.kept", "2026-12-01T00:00:00.000Z");
}

function signIn(userId: string): void {
  localStorage.setItem("shroud.session", JSON.stringify({ token: "", user: { id: userId, username: "u" }, device: { id: "d" } }));
  localStorage.setItem("shroud.last-active", String(Date.now()));
}

async function reset(): Promise<void> {
  vault.closeVault();
  await media.closeMediaDb();
  for (const name of await databases()) await request(indexedDB.deleteDatabase(name));
  localStorage.clear();
  sessionStorage.clear();
  registered = true;
  closedNotifications = 0;
  posted.length = 0;
  cacheStore.clear();
  cacheStore.set("transformers-cache", new Map());
  for (const [key, value] of Object.entries(BROWSER)) localStorage.setItem(key, value);
}

const ofAccount = (userId: string) =>
  Object.keys(localStorage)
    .filter((key) => key.startsWith(`shroud.a.${userId}.`))
    .sort()
    .map((key) => `${key}=${localStorage.getItem(key)}`)
    .join("\n");

/** The dialog's run: begin, then every step in order. */
async function runAll(scope: ReturnType<typeof wipe.wipeScope>) {
  const inventory = await wipe.beginWipe(scope);
  let last: Awaited<ReturnType<typeof wipe.runWipeStep>> | null = null;
  for (const step of wipe.WIPE_STEPS) last = await wipe.runWipeStep(step, { scope, token: null, inventory });
  return { inventory, leftovers: last!.leftovers ?? [] };
}

async function openVault(userId: string): Promise<void> {
  const secrets = await vault.derivePinSecrets("123456", undefined, 1000);
  vault.createVault(userId, { secrets, pepper: new Uint8Array(32), guardId: "g" }, new Uint8Array(32).fill(7));
}

// A sealed tab stays sealed until it reloads, so the cases that need one that is not come first.

/* --- quiet wipe of kept A while B is unlocked -------------------------------------------------- */

{
  await reset();
  seed(A, { kept: true });
  signIn(B);
  await openVault(B);
  await mediaOf(A, 2);
  savePlaintext("11111111-1111-4111-8111-111111111111", P, "B's message");
  // The worker left a marker for A, one for B, and an older one that names nobody.
  cacheStore.set(MARKERS, new Map([[`/device-removed/${A}`, "{}"], [`/device-removed/${B}`, "{}"], ["/device-removed", "1"]]));
  const first = wipe.wipeAccountQuietly(A);
  check(wipe.wipeAccountQuietly(A) === first, "a second call while it runs is the same wipe");
  const leftovers = await first;
  check(leftovers.length === 0, `A is erased and proven: ${JSON.stringify(leftovers)}`);
  check(markerPaths() === `/device-removed,/device-removed/${B}`, `only A's marker goes: ${markerPaths()}`);
  const again = wipe.wipeAccountQuietly(A);
  check(again !== first, "once done, a new call is a new wipe");
  await again;
  check(ofAccount(A) === "" && (await countIn(mediaDbName(A))) === -1, "nothing of A");
  check(!storageSealed() && vault.isVaultOpen(B), "B's tab is not sealed, and B's vault stays open");
  check(!posted.some((p) => p.data === "wipe"), "no tab is told to leave");
  check(Object.keys(BROWSER).every((key) => localStorage.getItem(key) !== null), "the browser items stay (D3)");
  check(registered && closedNotifications === 0, "the worker stays");
  savePlaintext("22222222-2222-4222-8222-222222222222", P, "written after");
  check(cacheStats().messages === 2, "B can still write");
  let refused = false;
  try {
    await wipe.wipeAccountQuietly(B);
  } catch {
    refused = true;
  }
  check(refused && vault.isVaultOpen(B), "the signed-in account is never wiped quietly");
}

/* --- clear cache: A kept, B unlocked ----------------------------------------------------------- */

{
  await reset();
  seed(A, { kept: true });
  signIn(B);
  await openVault(B);
  await mediaOf(A, 2);
  const aBefore = ofAccount(A);
  savePlaintext("33333333-3333-4333-8333-333333333333", P, "B's message");
  await media.saveMediaBlob("33333333-3333-4333-8333-333333333333", new Uint8Array([1, 2, 3]));
  check((await countIn(mediaDbName(B))) === 1, "B has a cached file");
  clearCache();
  await new Promise((resolve) => setTimeout(resolve, 50));
  check(cacheStats().messages === 0 && (await countIn(mediaDbName(B))) === 0, "B's messages and media go");
  check(ofAccount(A) === aBefore && (await countIn(mediaDbName(A))) === 2, "A's untouched");
}

/* --- B logs out, A kept ---------------------------------------------------------------------- */

{
  await reset();
  seed(A, { kept: true });
  seed(B);
  signIn(B);
  await mediaOf(A, 2);
  await mediaOf(B, 3);
  const aBefore = ofAccount(A);

  await workerState.mirrorSignedIn();
  check(signedInEntry() === B, `the worker is told B is signed in: ${signedInEntry()}`);
  const scope = wipe.wipeScope(B, true);
  check(scope.current && !scope.last, "B is signed in, and A stays");
  const run = await runAll(scope);
  check(run.inventory.media === 3 && run.inventory.messages === 2, `B's own counts (${JSON.stringify(run.inventory)})`);
  check(run.leftovers.length === 0, `verify finds nothing of B: ${JSON.stringify(run.leftovers)}`);
  check(ofAccount(B) === "", "no key of B");
  check(signedInEntry() === null, "the worker no longer counts B as signed in: A's pushes stay neutral");
  check(ofAccount(A) === aBefore, "A's keys, hash, anchor and kept mark untouched");
  check((await countIn(mediaDbName(A))) === 2 && (await countIn(mediaDbName(B))) === -1, "A's database stays, B's goes");
  check(keptAccounts().join() === A, "A is still kept");
  check(localStorage.getItem("shroud.session") === null && sessionStorage.length === 0, "the session went first");
  check(Object.keys(BROWSER).every((key) => localStorage.getItem(key) === null), "B was signed in: the browser items go (D3)");
  check(registered, "the worker and its subscription stay: A still needs its wake-up");
  check(closedNotifications === 1, "notifications on screen are closed");
  check(storageSealed(), "this tab is sealed, as before");
  check(posted.some((p) => p.channel === "shroud.device-wipe" && p.data === "wipe"), "other tabs are told, as before");
}

/* --- the last account logs out: the browser is emptied, as before ---------------------------- */

{
  await reset();
  seed(B);
  signIn(B);
  localStorage.setItem("shroud.pt.legacy", "left by a very old build");
  await mediaOf(B, 1);
  cacheStore.set(MARKERS, new Map([[`/device-removed/${B}`, "{}"], ["/device-removed", "1"]]));
  await workerState.mirrorSignedIn();
  const scope = wipe.wipeScope(B, true);
  check(scope.last, "nobody else is here");
  const run = await runAll(scope);
  check(run.leftovers.length === 0, `verify passes: ${JSON.stringify(run.leftovers)}`);
  check(!cacheStore.has(MARKERS) && cacheStore.has("transformers-cache"), "the markers go with every cache but the Whisper weights");
  check(!cacheStore.has(WORKER_STATE), "so does the worker's note of who is signed in, and nothing recreates it");
  check(localStorage.length === 0, `local storage is empty: ${Object.keys(localStorage).join()}`);
  check((await databases()).length === 0, "every database is gone");
  check(!registered, "the worker and its subscription go with the last account");
}

/* --- verify finds a leftover ------------------------------------------------------------------- */

{
  await reset();
  seed(A, { kept: true });
  seed(B);
  signIn(B);
  const scope = wipe.wipeScope(B, true);
  const inventory = await wipe.beginWipe(scope);
  for (const step of wipe.WIPE_STEPS.filter((s) => s !== "verify")) {
    await wipe.runWipeStep(step, { scope, token: null, inventory });
    // A tab that had not stopped yet writes one more key of B, after its step ran.
    if (step === "settings") localStorage.setItem(accountKey(B, `shroud.identity.${B}`), "late");
  }
  const found = await wipe.findLeftovers(scope);
  check(found.length === 1 && found[0].step === "keys", `reported against the keys step: ${JSON.stringify(found)}`);
  const again = await wipe.runWipeStep("verify", { scope, token: null, inventory });
  check((again.leftovers ?? []).length === 0 && ofAccount(B) === "", "trying again clears it, marker included");
  check(ofAccount(A).includes("kept"), "A untouched");
}

{
  // Another tab still holds B's media database open and does not let go.
  await reset();
  seed(A, { kept: true });
  seed(B);
  signIn(B);
  await mediaOf(B, 1);
  const held = await new Promise<IDBDatabase>((resolve) => {
    const req = indexedDB.open(mediaDbName(B));
    req.onsuccess = () => resolve(req.result);
  });
  const scope = wipe.wipeScope(B, true);
  const run = await runAll(scope);
  check(run.leftovers.some((l) => l.step === "media"), `the database still there is reported: ${JSON.stringify(run.leftovers)}`);
  check(ofAccount(B).includes("wipe-pending"), "and the marker stays for the next load");
  held.close();
  const again = await wipe.runWipeStep("verify", { scope, token: null, inventory: run.inventory });
  check((again.leftovers ?? []).length === 0 && (await countIn(mediaDbName(B))) === -1, "once it lets go, trying again clears it");
}

/* --- an interrupted wipe of B: finished on the next load, for B only -------------------------- */

{
  await reset();
  seed(A, { kept: true });
  seed(B);
  signIn(B);
  await mediaOf(A, 2);
  await mediaOf(B, 2);
  const aBefore = ofAccount(A);
  const scope = wipe.wipeScope(B, true);
  const inventory = await wipe.beginWipe(scope);
  await wipe.runWipeStep("session", { scope, token: null, inventory });
  await wipe.runWipeStep("messages", { scope, token: null, inventory });
  // The tab closes. The next page load: someone signs in as C before the wipe is finished.
  await media.closeMediaDb();
  check(ofAccount(B).includes("wipe-pending"), "B's marker is there");
  signIn(C);
  const finishing = wipe.finishWipeOnLoad();
  check(ofAccount(B).split("\n").every((line) => line.includes("wipe-pending")), "B's keys go before the first render");
  await finishing;
  check(ofAccount(B) === "", "B is finished, marker included");
  check((await countIn(mediaDbName(B))) === -1, "B's database too");
  check(ofAccount(A) === aBefore && (await countIn(mediaDbName(A))) === 2, "A untouched");
  check(JSON.parse(localStorage.getItem("shroud.session")!).user.id === C, "a new login as C does not stop it, nor is it touched");
  check(localStorage.getItem("shroud.theme") === "dark", "C's browser items stay");
}

/* --- the legacy pool: an account that leaves is no longer a candidate -------------------------- */

{
  await reset();
  seed(A, { kept: true });
  seed(B);
  signIn(B);
  localStorage.setItem("shroud.legacy-pool", JSON.stringify({ v: 1, candidates: [A, B], claimed: [] }));
  localStorage.setItem(`shroud.pt.${hash(9)}`, "e1.unclaimed");
  await runAll(wipe.wipeScope(B, true));
  check(JSON.parse(localStorage.getItem("shroud.legacy-pool")!).candidates.join() === A, "B leaves the candidates");
  check(localStorage.getItem(`shroud.pt.${hash(9)}`) !== null, "the pool stays for A (D4)");
  const leftovers = await wipe.wipeAccountQuietly(A);
  check(leftovers.length === 0, `the last candidate leaves cleanly: ${JSON.stringify(leftovers)}`);
  check(localStorage.getItem("shroud.legacy-pool") === null && localStorage.getItem(`shroud.pt.${hash(9)}`) === null, "the pool goes with the last candidate");
}

/* --- legacy items of the account, left where an older build put them -------------------------- */

{
  await reset();
  seed(A, { kept: true });
  seed(B);
  signIn(B);
  localStorage.setItem(`shroud.identity.${B}`, "e1.left-behind");
  localStorage.setItem(`shroud.pin.${B}`, "{}");
  localStorage.setItem(`shroud.identity.${A}`, "e1.left-behind");
  const run = await runAll(wipe.wipeScope(B, true));
  check(run.leftovers.length === 0, "verify passes");
  check(localStorage.getItem(`shroud.identity.${B}`) === null && localStorage.getItem(`shroud.pin.${B}`) === null, "B's legacy items go");
  check(localStorage.getItem(`shroud.identity.${A}`) !== null, "A's stay");
}

/* --- who is here (accountPresence) ----------------------------------------------------------- */

{
  await reset();
  const presence = await import("./accountPresence");
  seed(A, { kept: true });
  localStorage.setItem(accountKey(C, "shroud.wipe-pending"), JSON.stringify({ at: 1, current: false }));
  signIn(B);
  check(presence.accountsHere().sort().join() === [A, B].sort().join(), `a wipe marker alone is no account: ${presence.accountsHere().join()}`);
  check(presence.othersHere(B).join() === A && presence.isHere(A.toUpperCase()) && !presence.isHere(C), "others and isHere");
}

/* --- who is signed in, for the worker (step 8) ------------------------------------------------- */

{
  await reset();
  signIn(B);
  await workerState.mirrorSignedIn();
  check(signedInEntry() === B, "mirrored");
  // Several changes in a row: each write reads the session when it runs, so the last state wins.
  localStorage.removeItem("shroud.session");
  const cleared = workerState.mirrorSignedIn();
  signIn(A);
  await Promise.all([cleared, workerState.mirrorSignedIn()]);
  check(signedInEntry() === A, `the last state wins: ${signedInEntry()}`);
  localStorage.removeItem("shroud.session");
  await workerState.mirrorSignedIn();
  check(!cacheStore.has(WORKER_STATE), "nobody signed in: the cache goes");
  await workerState.mirrorSignedIn();
  check(!cacheStore.has(WORKER_STATE), "and clearing again does not create it");
}

/* --- signed-in accounts that are not open (docs/web-account-switching-plan.md §8) -------------- */

{
  const switching = await import("./accountSwitch");
  await reset();
  // A and C signed in, B open.
  seed(A);
  seed(C);
  for (const id of [A, C]) {
    localStorage.setItem(
      accountKey(id, "shroud.signed-in"),
      JSON.stringify({ session: { token: "", user: { id, username: id.slice(0, 2), share_code: "s" }, device: { id: "d" } }, at: Date.now() - (id === A ? 1000 : 2000) }),
    );
  }
  seed(B);
  signIn(B);
  check(switching.signedInAccounts().map((a) => a.userId).join() === `${B},${A},${C}`, "three signed in");

  // A quiet wipe of a signed-in account that is not open takes it off the list with the rest.
  await wipe.wipeAccountQuietly(C);
  check(ofAccount(C) === "" && !switching.signedInAccounts().some((a) => a.userId === C), "C is gone, list included");

  // The open account logs out: A keeps everything, and opens next, locked.
  const aBefore = ofAccount(A);
  const run = await runAll(wipe.wipeScope(B, true));
  check(run.leftovers.length === 0 && ofAccount(B) === "", `B is erased: ${JSON.stringify(run.leftovers)}`);
  check(ofAccount(A) === aBefore, "A's items, signed-in note included, byte for byte");
  check(switching.promoteNextAccount() === A, "A opens next");
  const open = JSON.parse(localStorage.getItem("shroud.session")!) as { user: { id: string } };
  check(open.user.id === A && localStorage.getItem(accountKey(A, "shroud.signed-in")) === null, "A is the open account");
}

console.log("account wipe selftest ok");
process.exit(0);
