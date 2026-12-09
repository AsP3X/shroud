/**
 * Moving a browser from the legacy layout to one namespace per account
 * (docs/web-account-storage-plan.md §5; test matrix §10.2 and §10.3). The fixtures are
 * localStorage dumps written by the real code of `f8f72206` (`scripts/legacyStorageFixtures.ts`),
 * so every check that an item opens after the move proves that old ciphertext still does.
 */
import fixtures from "./storageMigration.fixtures.json";

function memoryStorage(map: Map<string, string>): Storage {
  return {
    getItem: (key: string) => (map.has(key) ? map.get(key)! : null),
    setItem: (key: string, value: string) => {
      map.set(key, String(value));
    },
    removeItem: (key: string) => {
      map.delete(key);
    },
    key: (index: number) => [...map.keys()][index] ?? null,
    get length() {
      return map.size;
    },
    clear: () => map.clear(),
  };
}

const memory = new Map<string, string>();
Object.defineProperty(globalThis, "localStorage", { value: memoryStorage(memory), configurable: true });
Object.defineProperty(globalThis, "sessionStorage", { value: memoryStorage(new Map()), configurable: true });
Object.defineProperty(globalThis, "window", { value: globalThis, configurable: true });
Object.defineProperty(globalThis, "document", { value: { cookie: "", hidden: false }, configurable: true });

const { accountKey, parseLegacyName, sessionUserId } = await import("./accountStorage");
const { keptAccounts } = await import("./awaitingPhrase");
const { b64ToBytes } = await import("./crypto/bytes");
const { historyKeyFromMnemonic } = await import("./crypto/identity");
const { loadRatchet } = await import("./crypto/messageCrypto");
const { storedPeerKey } = await import("./crypto/peerIdentity");
const { loadPlaintext, loadPreview } = await import("./crypto/plaintextCache");
const { loadIdentity } = await import("./crypto/store");
const vault = await import("./crypto/vault");
const { sealLegacyStorage } = await import("./crypto/vaultAccess");
const { contactName } = await import("./contactNames");
const { readTokenHash, tokenHash } = await import("./deviceRemoval");
const { finishWipeOnLoad } = await import("./deviceWipe");
const { claimLegacyPool, migrateOnLoad } = await import("./storageMigration");
const { clearSession, loadDeviceAnchor, loadSession } = await import("./session");
const { history } = await import("./voice/language");

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

type Account = {
  pin: string;
  guard: string;
  pepper: string;
  phrase: string[];
  peer: string;
  bodies: Record<string, [string, string]>;
  preview: string;
  contactName: string;
  stats: string;
};
type Fixture = { storage: [string, string][]; accounts: Record<string, Account> };
const FIXTURES = fixtures as unknown as Record<string, Fixture>;

const A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const P = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const Q = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
const HASHED = /\.(pt|preview|ratchet|peer-key)\.[0-9a-f]{64}$/;

function load(name: string, change?: (entries: Map<string, string>) => void): Fixture {
  vault.closeVault();
  memory.clear();
  for (const [key, value] of FIXTURES[name].storage) memory.set(key, value);
  change?.(memory);
  return FIXTURES[name];
}

/** What a page load does before the first render. */
async function boot(): Promise<void> {
  migrateOnLoad();
  // The browser-only part (databases, caches, cookies, push) does not run in Node.
  await finishWipeOnLoad()?.catch(() => undefined);
}

const legacyItems = () =>
  [...memory.keys()].filter(
    (key) =>
      parseLegacyName(key) !== null ||
      ["shroud.token-hash", "shroud.device-anchor", "shroud.awaiting-phrase"].includes(key),
  );
const poolItems = () => [...memory.keys()].filter((key) => !key.startsWith("shroud.a.") && (HASHED.test(key) || key === "transcription.languageStats"));
const inNamespace = (user: string) => [...memory.keys()].filter((key) => key.startsWith(`shroud.a.${user}.`));
const pool = () => JSON.parse(memory.get("shroud.legacy-pool") ?? "null") as { candidates: string[]; claimed: string[] } | null;

async function openWithPin(user: string, account: Account): Promise<void> {
  const guard = vault.vaultPinGuard(user);
  check(guard !== null, `${user}: the vault record and its PIN wrap are readable`);
  const secrets = await vault.derivePinSecrets(account.pin, guard!.salt, guard!.iter);
  check(
    vault.openVaultWithPin(user, { secrets, pepper: b64ToBytes(account.pepper), guardId: guard!.guardId }),
    `${user}: the PIN opens the moved vault`,
  );
}

/** Everything the account saved opens again. */
function checkAccount(user: string, account: Account, opts: { stranger: boolean; stats: boolean }): void {
  check(loadIdentity(user)?.userId === user, `${user}: identity opens`);
  check(loadRatchet(user, account.peer) !== null, `${user}: ratchet opens`);
  for (const [id, [sender, body]] of Object.entries(account.bodies)) {
    if (sender === Q && !opts.stranger) continue;
    check(loadPlaintext(id, sender) === body, `${user}: the body from ${sender} opens`);
    check(loadPlaintext(id, user === sender ? P : user) === null, `${user}: and not as someone else's`);
  }
  check(loadPreview(user, account.peer)?.text === account.preview, `${user}: preview opens`);
  check(contactName(user, account.peer) === account.contactName, `${user}: contact name opens`);
  check(storedPeerKey(account.peer) !== null, `${user}: pinned peer key opens`);
  if (opts.stats) check(Object.keys(history(account.peer)).includes(account.stats), `${user}: statistics open`);
}

/* --- §10.2 one account ----------------------------------------------------------------------- */

{
  // Signed in, locked.
  const fx = load("signed-in");
  await boot();
  check(legacyItems().length === 0, `nothing is left under a legacy name: ${legacyItems().join(" ")}`);
  for (const key of memory.keys()) {
    check(key.startsWith(`shroud.a.${A}.`) || key === "shroud.session" || key === "shroud.last-active", `${key} is in A's namespace`);
  }
  for (const [key, value] of fx.storage) {
    if (key === "shroud.session" || key === "shroud.last-active") continue;
    check(memory.get(accountKey(A, key)) === value, `${key} moved unchanged`);
  }
  check(loadSession()?.token === "", "the session is there, locked");
  check(readTokenHash() === tokenHash("token-A"), "the removal check asks with A's hash");
  check(loadDeviceAnchor("user_1") === "device-1", "the next login reuses A's device");
  await openWithPin(A, fx.accounts[A]);
  checkAccount(A, fx.accounts[A], { stranger: true, stats: true });
  check(loadSession()?.token === "token-A", "the token opens");

  // Idempotent.
  const before = new Map(memory);
  const again = migrateOnLoad();
  check(again.moved === 0 && again.deleted === 0, "a second run moves and deletes nothing");
  check([...before].every(([k, v]) => memory.get(k) === v) && before.size === memory.size, "and changes nothing");
}

{
  // Kept (signed out with the chats).
  const fx = load("kept");
  await boot();
  check(keptAccounts().join() === A, "A is kept");
  check(memory.get(accountKey(A, "shroud.token-hash")) === fx.storage.find(([k]) => k === "shroud.token-hash")?.[1], "hash moved");
  check(memory.has(accountKey(A, "shroud.device-anchor")), "anchor moved");
  check(!memory.has("shroud.awaiting-phrase") && !memory.has("shroud.legacy-pool"), "no note, no pool");
  for (const [key, value] of fx.storage) {
    if (key === "shroud.awaiting-phrase") continue;
    check(memory.get(accountKey(A, key)) === value, `${key} kept and moved`);
  }
  check(readTokenHash() === tokenHash("token-A"), "a removal of the kept account can still be asked about");
  await openWithPin(A, fx.accounts[A]);
  checkAccount(A, fx.accounts[A], { stranger: true, stats: true });
}

{
  // Pre-vault plaintext, signed in: moved in the clear, sealed by the first unlock (vault.selftest).
  load("signed-in", (m) => {
    for (const key of [...m.keys()]) if (key !== "shroud.session" && key !== "shroud.last-active") m.delete(key);
    m.set(`shroud.identity.${A}`, "{}");
    m.set(`shroud.pin.${A}`, '{"salt":"ab","hash":"x"}');
    m.set(`shroud.pt.${P}`, '{"t":"text","c":"old"}');
    m.set(`shroud.preview.${A}.${P}`, '{"text":"old"}');
    m.set(`shroud.ratchet.${A}.${P}`, '{"old":1}');
    m.set(`shroud.preview.${Q}.${P}`, '{"text":"theirs"}');
    m.set("transcription.languageStats", '{"*":{"de":1}}');
  });
  await boot();
  for (const key of [`shroud.identity.${A}`, `shroud.pt.${P}`, `shroud.preview.${A}.${P}`, `shroud.ratchet.${A}.${P}`, "transcription.languageStats"]) {
    check(memory.has(accountKey(A, key)) && !memory.has(key), `${key} moved to A, still in the clear for the first unlock`);
  }
  check(memory.has(`shroud.pin.${A}`), "the old PIN hash stays for the first unlock to check and delete");
  check(memory.has(accountKey(Q, `shroud.preview.${Q}.${P}`)), "another owner's goes to that owner");
}

{
  // Old leftovers: account data, no session, no note — swept as before, browser items too.
  load("kept", (m) => {
    m.delete("shroud.awaiting-phrase");
    m.set("shroud.theme", "dark");
  });
  await boot();
  check(memory.size === 0, `an old logout's leftovers are swept: ${[...memory.keys()].join(" ")}`);
}

{
  // An older build's interrupted wipe.
  load("signed-in", (m) => {
    m.delete("shroud.session");
    m.set("shroud.wipe-pending", "1");
  });
  await boot();
  check([...memory.keys()].every((key) => key === "shroud.wipe-pending"), "erased; only the marker can wait for the verify step");
}

{
  // A note whose vault is gone protects nothing.
  load("kept", (m) => m.delete(`shroud.vault.${A}`));
  await boot();
  check(memory.size === 0, "a note without a vault: swept");
}

/* --- §10.3 two accounts mixed ---------------------------------------------------------------- */

{
  // A kept, B signed in.
  const fx = load("kept-then-b");
  const hashedBefore = poolItems().length;
  await boot();
  check(memory.has(accountKey(A, `shroud.vault.${A}`)) && memory.has(accountKey(A, `shroud.identity.${A}`)), "A's named items in A's namespace");
  check(memory.has(accountKey(B, `shroud.vault.${B}`)) && memory.has(accountKey(B, `shroud.token.${B}`)), "B's in B's");
  check(poolItems().length === hashedBefore && hashedBefore === 13, "the hashed items and the statistics wait in the pool");
  check(pool()?.candidates.slice().sort().join() === [A, B].join(), "both may own them");
  check(keptAccounts().join() === A, "A is kept, B is signed in");
  check(sessionUserId() === B && readTokenHash() === tokenHash("token-B"), "the slot's hash is B's");
  check(loadDeviceAnchor("user_2") === "device-2", "the slot's anchor is B's");

  // B unlocks: it claims what opens with its key, nothing of A's.
  await openWithPin(B, fx.accounts[B]);
  await sealLegacyStorage(B);
  const claimed = inNamespace(B).filter((key) => HASHED.test(key) || key.endsWith(".transcription.languageStats"));
  check(claimed.length === 6, `B's ratchet, preview, peer key, statistics and two bodies are B's now (${claimed.length})`);
  check(poolItems().length === 7, "A's six and B's body from a stranger stay");
  checkAccount(B, fx.accounts[B], { stranger: false, stats: true });

  // Unknown sender: not deleted while a candidate is left.
  await boot();
  await boot();
  check(poolItems().length === 7, "the pool survives further loads");

  // B learns of the stranger; then B signs out and A comes back with the phrase.
  await claimLegacyPool(B, [Q]);
  check(poolItems().length === 6, "B's body from the stranger is claimed once B knows the sender");
  clearSession();
  check(keptAccounts().length === 2, "both kept now");
  await boot();
  check(poolItems().length === 6, "nobody signed in: the pool is still complete");
  check(vault.openVaultWithPhrase(A, historyKeyFromMnemonic(fx.accounts[A].phrase)), "A's phrase opens A's moved vault");
  await sealLegacyStorage(A);
  check(poolItems().length === 1, "A claimed all but the body from the stranger");
  await claimLegacyPool(A, [Q]);
  check(poolItems().length === 0, "and that one once A knows the sender");
  check(!memory.has("shroud.legacy-pool"), "an empty pool is dropped");
  // A's statistics were overwritten by B in the old build (plan P9), so they are not checked.
  checkAccount(A, fx.accounts[A], { stranger: true, stats: false });
}

{
  // A's vault beside B's session, with no note (a build before the reload on "Use a different
  // account"): A is kept, not erased.
  load("mixed-no-note");
  await boot();
  const aItems = inNamespace(A).length;
  check(keptAccounts().join() === A, "A is kept");
  await boot();
  await boot();
  check(inNamespace(A).length === aItems && aItems > 0, "and still there after more loads");
  check(memory.has(accountKey(A, `shroud.token.${A}`)), "A's sealed token too: only A's own sign-out removes it");
}

console.log("storage migration selftest ok");
