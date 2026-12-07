/**
 * The migration stopped part-way (docs/web-account-storage-plan.md §5.6, test matrix §10.4), and
 * the signal to tabs of an older build (§5.7, §10.5).
 *
 * The crash test stops a run at every single storage write or removal in turn — a closed tab —
 * and then lets the next load finish. Each time the result must equal an uninterrupted run:
 * nothing lost, nothing doubled.
 */
import fixtures from "./storageMigration.fixtures.json";

const memory = new Map<string, string>();
/** Storage calls that change something, counted; the one after `stopAfter` throws. */
let changes = 0;
let stopAfter = Infinity;
/** Characters storage holds before `setItem` fails with a quota error. */
let capacity = Infinity;
const used = () => [...memory].reduce((n, [k, v]) => n + k.length + v.length, 0);

const storage: Storage = {
  getItem: (key: string) => (memory.has(key) ? memory.get(key)! : null),
  setItem: (key: string, value: string) => {
    if (++changes > stopAfter) throw new Error("the tab was closed");
    const grows = key.length + String(value).length - (memory.has(key) ? key.length + memory.get(key)!.length : 0);
    if (used() + grows > capacity) throw new DOMException("full", "QuotaExceededError");
    memory.set(key, String(value));
  },
  removeItem: (key: string) => {
    if (++changes > stopAfter) throw new Error("the tab was closed");
    memory.delete(key);
  },
  key: (index: number) => [...memory.keys()][index] ?? null,
  get length() {
    return memory.size;
  },
  clear: () => memory.clear(),
};

/** Messages posted on each BroadcastChannel name, and the listeners per name. */
const posted: { channel: string; data: unknown }[] = [];
const listeners = new Map<string, ((event: { data: unknown }) => void)[]>();
class FakeChannel {
  onmessage: ((event: { data: unknown }) => void) | null = null;
  constructor(readonly name: string) {
    const list = listeners.get(name) ?? [];
    list.push((event) => this.onmessage?.(event));
    listeners.set(name, list);
  }
  postMessage(data: unknown): void {
    posted.push({ channel: this.name, data });
  }
  close(): void {}
}
const replaced: string[] = [];

Object.defineProperty(globalThis, "localStorage", { value: storage, configurable: true });
Object.defineProperty(globalThis, "sessionStorage", { value: { ...storage, clear: () => undefined }, configurable: true });
Object.defineProperty(globalThis, "window", { value: globalThis, configurable: true });
Object.defineProperty(globalThis, "location", { value: { replace: (to: string) => replaced.push(to) }, configurable: true });
Object.defineProperty(globalThis, "BroadcastChannel", { value: FakeChannel, configurable: true });

const { accountKey } = await import("./accountStorage");
const { keptAccounts } = await import("./awaitingPhrase");
const { b64ToBytes } = await import("./crypto/bytes");
const { historyKeyFromMnemonic } = await import("./crypto/identity");
const { loadPreview, replacePreview } = await import("./crypto/plaintextCache");
const vault = await import("./crypto/vault");
const { followWipesInOtherTabs } = await import("./deviceWipe");
const { claimLegacyPool, migrateOnLoad } = await import("./storageMigration");
const { clearSession } = await import("./session");
const { storageSealed } = await import("./storageSeal");
const { history, record } = await import("./voice/language");

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

type Account = { pin: string; pepper: string; phrase: string[]; peer: string; preview: string; bodies: Record<string, [string, string]> };
type Fixture = { storage: [string, string][]; accounts: Record<string, Account> };
const FIXTURES = fixtures as unknown as Record<string, Fixture>;
const A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const P = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const HASHED = /\.(pt|preview|ratchet|peer-key)\.[0-9a-f]{64}$/;

function load(name: string): Fixture {
  vault.closeVault();
  memory.clear();
  stopAfter = Infinity;
  capacity = Infinity;
  for (const [key, value] of FIXTURES[name].storage) memory.set(key, value);
  return FIXTURES[name];
}

/** Storage as a comparable string; the time an account was kept differs from run to run. */
function state(): string {
  return [...memory]
    .map(([k, v]) => `${k}=${k.endsWith(".kept") ? "<time>" : v}`)
    .sort()
    .join("\n");
}

const poolItems = () => [...memory.keys()].filter((key) => !key.startsWith("shroud.a.") && (HASHED.test(key) || key === "transcription.languageStats"));

async function openWithPin(user: string, account: Account): Promise<void> {
  const guard = vault.vaultPinGuard(user)!;
  const secrets = await vault.derivePinSecrets(account.pin, guard.salt, guard.iter);
  check(vault.openVaultWithPin(user, { secrets, pepper: b64ToBytes(account.pepper), guardId: guard.guardId }), `${user} opens`);
}

/* --- a run stopped at every write or removal ------------------------------------------------- */

for (const name of ["signed-in", "kept", "kept-then-b", "mixed-no-note"]) {
  load(name);
  changes = 0;
  migrateOnLoad();
  const clean = state();
  const steps = changes;
  check(steps > 5, `${name}: the run changes storage (${steps})`);
  for (let n = 0; n < steps; n++) {
    load(name);
    changes = 0;
    stopAfter = n;
    migrateOnLoad();
    stopAfter = Infinity;
    migrateOnLoad();
    check(state() === clean, `${name}: stopped after ${n} of ${steps} changes, the next load ends where a whole run does`);
  }
}

/* --- out of space ---------------------------------------------------------------------------- */

{
  const fx = load("signed-in");
  // Room to copy the vault record (moved first), not the larger identity after it.
  const record = memory.get(`shroud.vault.${A}`)!.length;
  check(memory.get(`shroud.identity.${A}`)!.length > record + 100, "the identity is the larger item");
  capacity = used() + record + 100;
  const run = migrateOnLoad();
  check(run.failed > 0 && run.moved > 0, `a full store stops the run part-way (${run.moved} moved)`);
  const left = poolItems().length + [...memory.keys()].filter((k) => k.startsWith("shroud.") && !k.startsWith("shroud.a.") && k.includes(A)).length;
  check(left > 0, "some items are still under their legacy names");
  capacity = Infinity;
  await openWithPin(A, fx.accounts[A]);
  const [id, [sender, body]] = Object.entries(fx.accounts[A].bodies)[0];
  const { loadPlaintext } = await import("./crypto/plaintextCache");
  check(loadPlaintext(id, sender) === body, "what was not moved still opens, read where it is");
  check(loadPreview(A, P)?.text === fx.accounts[A].preview, "the preview too");
  vault.closeVault();
  migrateOnLoad();
  check(poolItems().length === 0, "with room again, the next load finishes");
  check(!memory.has("shroud.legacy-pool"), "and drops the pool record");
}

/* --- the legacy copy is the newer one -------------------------------------------------------- */

{
  const fx = load("signed-in");
  migrateOnLoad();
  await openWithPin(A, fx.accounts[A]);
  const name = [...memory.keys()].find((k) => k.includes(".preview."))!.replace(`shroud.a.${A}.`, "shroud.");
  // A tab of an older build wrote it after the move.
  const newer = vault.sealForStorage(name, JSON.stringify({ text: "written by an old tab", at: "2026-12-01T00:00:00.000Z", isMine: true, me: A, peer: P }))!;
  memory.set(name, newer);
  vault.closeVault();
  migrateOnLoad();
  check(memory.get(accountKey(A, name)) === newer && !memory.has(name), "the legacy copy wins and replaces the moved one");
}

/* --- a stale interrupted-wipe marker beside a session ---------------------------------------- */

{
  load("signed-in");
  memory.set("shroud.wipe-pending", "1");
  migrateOnLoad();
  check(!memory.has("shroud.wipe-pending"), "the stale marker goes");
  check(memory.has(accountKey(A, `shroud.vault.${A}`)) && memory.has("shroud.session"), "nothing else does");
}

/* --- an item left behind, then written by the new build -------------------------------------- */

{
  const fx = load("signed-in");
  migrateOnLoad();
  const nsKey = [...memory.keys()].find((k) => k.includes(".preview."))!;
  const name = nsKey.replace(`shroud.a.${A}.`, "shroud.");
  memory.set(name, memory.get(nsKey)!); // left behind under its legacy name
  await openWithPin(A, fx.accounts[A]);
  replacePreview(A, P, { text: "newer", at: "2026-12-02T00:00:00.000Z", isMine: true });
  check(!memory.has(name), "the write drops the older legacy copy");
  vault.closeVault();
  migrateOnLoad();
  await openWithPin(A, fx.accounts[A]);
  check(loadPreview(A, P)?.text === "newer", "so the next load cannot bring the old one back");
}

/* --- the statistics of A, while B is open ---------------------------------------------------- */

{
  const fx = load("kept-then-b");
  // The old build kept only B's statistics (plan P9); put back A's, sealed under A's key.
  check(vault.openVaultWithPhrase(A, historyKeyFromMnemonic(fx.accounts[A].phrase)), "A's vault opens");
  const aStats = vault.sealForStorage("transcription.languageStats", JSON.stringify({ [P]: { de: 1 }, "*": { de: 1 } }))!;
  vault.closeVault();
  memory.set("transcription.languageStats", aStats);
  migrateOnLoad();
  await openWithPin(B, fx.accounts[B]);
  check(Object.keys(history(P)).length === 0, "B cannot read A's statistics");
  record("fr", P, 1);
  check(memory.get("transcription.languageStats") === aStats, "and writing its own leaves A's in the pool");
  clearSession();
  check(vault.openVaultWithPhrase(A, historyKeyFromMnemonic(fx.accounts[A].phrase)), "A comes back");
  await claimLegacyPool(A);
  check(Object.keys(history(P)).join() === "de", "and finds its own statistics");
  check(keptAccounts().join() === `${B},${A}`, "both stay kept, B signed out last");
}

/* --- tabs of an older build (§5.7, §10.5) ---------------------------------------------------- */

{
  load("signed-in");
  posted.length = 0;
  migrateOnLoad();
  check(posted.length === 1 && posted[0].channel === "shroud.device-wipe" && posted[0].data === "wipe", "old tabs are told to leave");
  migrateOnLoad();
  check(posted.length === 1, "only while legacy items exist");

  followWipesInOtherTabs();
  const deliver = () => listeners.get("shroud.device-wipe")!.forEach((listen) => listen({ data: "wipe" }));
  deliver();
  check(!storageSealed() && replaced.length === 0, "a new tab ignores that signal while the session is there");
  memory.delete("shroud.session");
  deliver();
  check(storageSealed() && replaced.join() === "/", "and follows a real logout, which removed the session first");
}

console.log("storage migration crash selftest ok");
