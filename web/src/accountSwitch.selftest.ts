/**
 * Several accounts signed in on one browser (docs/web-account-switching-plan.md §2–§3): one open,
 * the others remembered with their session facts; opening one keeps the others' sealed tokens,
 * hashes and PINs byte for byte; other tabs follow a switch; nothing opens during a call; an
 * account away too long asks for its phrase; the next account opens when nobody is.
 */
Object.defineProperty(globalThis, "window", { value: globalThis, configurable: true });
Object.defineProperty(globalThis, "document", {
  value: { get cookie() { return ""; }, set cookie(_: string) {}, hidden: false, addEventListener() {}, removeEventListener() {} },
  configurable: true,
});

/** BroadcastChannel messages, by channel; and the listeners other tabs would have. */
const posted: { channel: string; data: unknown }[] = [];
const channelListeners = new Map<string, Set<(e: { data: unknown }) => void>>();
class FakeChannel {
  constructor(readonly name: string) {}
  postMessage(data: unknown): void {
    posted.push({ channel: this.name, data });
  }
  addEventListener(_: string, fn: (e: { data: unknown }) => void): void {
    if (!channelListeners.has(this.name)) channelListeners.set(this.name, new Set());
    channelListeners.get(this.name)!.add(fn);
  }
  removeEventListener(_: string, fn: (e: { data: unknown }) => void): void {
    channelListeners.get(this.name)?.delete(fn);
  }
  close(): void {}
}
Object.defineProperty(globalThis, "BroadcastChannel", { value: FakeChannel, configurable: true });

type StorageListener = (e: { key: string; oldValue: string | null; newValue: string | null }) => void;
const storageListeners = new Set<StorageListener>();
const realAdd = globalThis.addEventListener?.bind(globalThis) as ((type: string, fn: unknown) => void) | undefined;
Object.defineProperty(globalThis, "addEventListener", {
  value: (type: string, fn: unknown) => (type === "storage" ? storageListeners.add(fn as StorageListener) : realAdd?.(type, fn)),
  configurable: true,
});
Object.defineProperty(globalThis, "removeEventListener", {
  value: (type: string, fn: unknown) => (type === "storage" ? storageListeners.delete(fn as StorageListener) : undefined),
  configurable: true,
});

const { accountKey } = await import("./accountStorage");
const switching = await import("./accountSwitch");
const { keptAccounts } = await import("./awaitingPhrase");
const { PHRASE_PENDING_KEY, saveSession } = await import("./session");
const { hasOrphanedAccountData, leftoverAccounts } = await import("./deviceWipe");

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

const A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const C = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const DAY = 24 * 60 * 60 * 1000;
const meta = (id: string, name: string) => ({ token: "", user: { id, username: name, share_code: "s" }, device: { id: `dev-${name}` } });

/** What an account keeps that a switch must never touch: vault record, sealed token, hash, anchor. */
function seed(id: string): void {
  const set = (name: string, value: string) => localStorage.setItem(accountKey(id, name), value);
  set(`shroud.vault.${id}`, `{"v":1,"salt":"s","phrase":"p","iter":1,"pin":"wrap-${id}"}`);
  set(`shroud.token.${id}`, `e1.sealed-token-${id}`);
  set(`shroud.identity.${id}`, `e1.identity-${id}`);
  set("shroud.token-hash", `hash-${id}`);
  set("shroud.device-anchor", JSON.stringify({ username: id.slice(0, 4), deviceId: `dev-${id}` }));
}
const own = (id: string) =>
  Object.keys(localStorage)
    .filter((k) => k.startsWith(`shroud.a.${id}.`) && !k.endsWith(".signed-in"))
    .sort()
    .map((k) => `${k}=${localStorage.getItem(k)}`)
    .join("\n");
const openId = () => (JSON.parse(localStorage.getItem("shroud.session") ?? "null") as { user: { id: string } } | null)?.user.id ?? null;
/** What a login does to the session pointer (saveSession overwrites it). */
const login = (id: string, name: string) => localStorage.setItem("shroud.session", JSON.stringify(meta(id, name)));

let notified = 0;
switching.onAccountsChanged(() => notified++);

// One account: it is the only one, and there is room for two more.
seed(A);
login(A, "alice");
check(switching.signedInAccounts().map((a) => a.userId).join() === A, "one open account");
check(switching.canAddAccount(), "room for more");

// Add B: A is remembered first, then B's login overwrites the pointer.
const aBefore = own(A);
check(switching.rememberOpenAccount() === A, "the open account is remembered");
check(openId() === A, "remembering leaves the pointer for the next login to overwrite");
check(switching.signedInAccounts().map((a) => `${a.userId}:${a.open}`).join() === `${A}:true`, "still open, A is listed once");
seed(B);
login(B, "bob");
let list = switching.signedInAccounts();
check(list.map((a) => `${a.userId}:${a.open}`).join() === `${B}:true,${A}:false`, `B open, A signed in: ${JSON.stringify(list)}`);
check(own(A) === aBefore, "A's token, hash, vault and anchor are untouched by remembering");
check(sessionStorage.getItem("shroud.locked") === "1", "remembering locks: the vault is closed");

// Open A again: B is remembered, A's own facts come back, locked; everyone hears of it.
const bBefore = own(B);
posted.length = 0;
notified = 0;
check(switching.openAccount(A) === "opened", "A opens");
check(openId() === A, "the pointer names A");
check(localStorage.getItem(accountKey(A, "shroud.signed-in")) === null, "A is no longer remembered as not open");
check(localStorage.getItem(accountKey(B, "shroud.signed-in")) !== null, "B is");
check(own(A) === aBefore && own(B) === bBefore, "neither account's token, hash, vault or anchor changed");
check(sessionStorage.getItem("shroud.locked") === "1", "A opens locked: its PIN comes next");
check(posted.some((p) => p.channel === "shroud.accounts" && (p.data as { type: string }).type === "switch"), "other tabs are told");
check(notified === 1, "this page is told");
check(switching.openAccount(A) === "opened" && notified === 1, "opening the open account changes nothing");
check(switching.openAccount(C) === "unknown", "an account not signed in here cannot be opened");

// Three is the most.
seed(C);
switching.rememberOpenAccount();
login(C, "carol");
check(switching.signedInAccounts().length === 3 && !switching.canAddAccount(), "three accounts: no room for a fourth");

// Not during a call.
const unblock = switching.blockSwitching(() => "End the call to switch accounts");
check(switching.openAccount(A) === "busy" && openId() === C, "a call keeps the open account open");
check(switching.switchBlockedBy() === "End the call to switch accounts", "and says why");
unblock();
check(switching.switchBlockedBy() === null, "the call ended");

// Away more than 14 days: the phrase again, not the PIN.
const stale = JSON.parse(localStorage.getItem(accountKey(B, "shroud.signed-in"))!) as { at: number };
localStorage.setItem(accountKey(B, "shroud.signed-in"), JSON.stringify({ ...stale, at: Date.now() - 15 * DAY }));
check(switching.openAccount(B) === "expired", "B is expired");
check(openId() === C, "the open account stays open");
check(keptAccounts().includes(B), "B waits for its phrase");
check(localStorage.getItem(accountKey(B, "shroud.token." + B)) === null, "B's sealed token is gone, as after 14 idle days");
check(localStorage.getItem(accountKey(B, "shroud.identity." + B)) !== null, "B's chats and keys stay for the phrase");
check(!switching.signedInAccounts().some((a) => a.userId === B), "B is not signed in any more");

// Nobody open (the open account logged out): the most recently open account opens, locked.
seed(B);
switching.rememberOpenAccount(); // C, open until now
login(B, "bob");
const setAt = (id: string, at: number) => {
  const stored = JSON.parse(localStorage.getItem(accountKey(id, "shroud.signed-in"))!) as object;
  localStorage.setItem(accountKey(id, "shroud.signed-in"), JSON.stringify({ ...stored, at }));
};
setAt(A, Date.now() - 2 * DAY);
setAt(C, Date.now() - 1 * DAY);
check(switching.signedInAccounts().map((a) => a.userId).join() === `${B},${C},${A}`, "most recently open first");
localStorage.removeItem("shroud.session"); // B logged out
// The load-time sweep runs before anything opens: signed-in accounts are nobody's leftovers.
const bKept = localStorage.getItem(accountKey(B, "shroud.kept"))!;
localStorage.removeItem(accountKey(B, "shroud.kept")); // no account waits for its phrase either
check(!hasOrphanedAccountData(localStorage), "with nobody open, the signed-in accounts keep the browser from a sweep");
localStorage.setItem(accountKey(B, "shroud.kept"), bKept);
const D = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
localStorage.setItem(accountKey(D, "shroud.identity." + D), "e1.left-behind"); // a sign-out from before vaults
check(leftoverAccounts(localStorage).join() === D, "only an account nobody keeps is a leftover; the signed-in ones stay");
localStorage.removeItem(accountKey(D, "shroud.identity." + D));
sessionStorage.setItem(PHRASE_PENDING_KEY, B);
check(switching.promoteNextAccount() === null, "not while this tab waits for an account's phrase");
sessionStorage.removeItem(PHRASE_PENDING_KEY);
localStorage.setItem(accountKey(C, "shroud.wipe-pending"), JSON.stringify({ at: 1, current: false }));
check(switching.promoteNextAccount() === A, "an account being wiped is skipped; the next one opens");
check(openId() === A && sessionStorage.getItem("shroud.locked") === "1", "A opens locked");
check(switching.promoteNextAccount() === null, "somebody is open: nothing to do");
localStorage.removeItem(accountKey(C, "shroud.wipe-pending"));

// Add account: a login that replaces the open account keeps it signed in, locked, untouched.
const E = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
const aKept = own(A);
saveSession({ token: "tok-e", user: { id: E, username: "eve", share_code: "s" }, device: { id: "dev-eve" } } as Parameters<
  typeof saveSession
>[0]);
check(openId() === E, "the new account is open");
check(switching.signedInAccounts().some((a) => a.userId === A && !a.open), "the account open before stays signed in");
check(own(A) === aKept, "with its vault, sealed token, hash and anchor byte for byte");
check(!JSON.parse(localStorage.getItem(accountKey(A, "shroud.signed-in"))!).session.token, "its note holds no token");
saveSession({ token: "tok-e2", user: { id: E, username: "eve", share_code: "s" }, device: { id: "dev-eve" } } as Parameters<
  typeof saveSession
>[0]);
check(localStorage.getItem(accountKey(E, "shroud.signed-in")) === null, "logging in again as the open account remembers nothing");

// Other tabs: a switch elsewhere locks this one and reloads onto it.
let followed = 0;
const stop = switching.followAccountSwitches(() => followed++);
const storage = (oldId: string | null, newId: string | null) => {
  for (const fn of storageListeners)
    fn({
      key: "shroud.session",
      oldValue: oldId ? JSON.stringify(meta(oldId, "x")) : null,
      newValue: newId ? JSON.stringify(meta(newId, "y")) : null,
    });
};
storage(null, A);
check(followed === 0, "a login where nobody was open changes nothing here");
storage(B, B);
check(followed === 0, "the same account (a share-code change) is no switch");
storage(B, A);
check(followed === 1, "another account opened elsewhere: this tab follows");
storage(A, C);
check(followed === 1, "once");
stop();
let byChannel = 0;
const stop2 = switching.followAccountSwitches(() => byChannel++);
for (const fn of channelListeners.get("shroud.accounts") ?? []) fn({ data: { type: "switch", user: A } });
check(byChannel === 1, "the channel works too");
stop2();

console.log("account switch selftest ok");
