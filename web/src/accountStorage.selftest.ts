/**
 * Account storage (docs/web-account-storage-plan.md §3.3, §5.1, §5.4): every account item lives
 * in its account's namespace under a name `accountKey` builds and `parseAccountKey` reads back,
 * and the vault's storage functions are the only code that touches one. A legacy copy is found by
 * reads, and dropped by writes and removals, only when it is the account's own.
 */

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

const storage = await import("./accountStorage");
const { accountKey, parseAccountKey, parseLegacyName } = storage;
const vault = await import("./crypto/vault");

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

function throws(run: () => unknown): boolean {
  try {
    run();
    return false;
  } catch {
    return true;
  }
}

const U = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const OTHER = "6ba7b810-9dad-11d1-80b4-00c04fd430c8";
const HASH = "0123456789abcdef".repeat(4);

/* --- accountKey / parseAccountKey ------------------------------------------------------------ */

// Every logical name of plan §3.3, plus the pre-vault names a first unlock still seals.
const logical: [string, string][] = [
  [`shroud.vault.${U}`, `shroud.a.${U}.vault.${U}`],
  [`shroud.identity.${U}`, `shroud.a.${U}.identity.${U}`],
  [`shroud.token.${U}`, `shroud.a.${U}.token.${U}`],
  [`shroud.contact-names.${U}`, `shroud.a.${U}.contact-names.${U}`],
  [`shroud.contact-names.published.${U}`, `shroud.a.${U}.contact-names.published.${U}`],
  [`shroud.pt.${HASH}`, `shroud.a.${U}.pt.${HASH}`],
  [`shroud.preview.${HASH}`, `shroud.a.${U}.preview.${HASH}`],
  [`shroud.ratchet.${HASH}`, `shroud.a.${U}.ratchet.${HASH}`],
  [`shroud.peer-key.${HASH}`, `shroud.a.${U}.peer-key.${HASH}`],
  [`shroud.boxauth.${HASH}`, `shroud.a.${U}.boxauth.${HASH}`],
  ["transcription.languageStats", `shroud.a.${U}.transcription.languageStats`],
  ["shroud.token-hash", `shroud.a.${U}.token-hash`],
  ["shroud.device-anchor", `shroud.a.${U}.device-anchor`],
  ["shroud.kept", `shroud.a.${U}.kept`],
  [`shroud.pt.${OTHER}`, `shroud.a.${U}.pt.${OTHER}`],
  [`shroud.preview.${U}.${OTHER}`, `shroud.a.${U}.preview.${U}.${OTHER}`],
  [`shroud.ratchet.${U}.${OTHER}`, `shroud.a.${U}.ratchet.${U}.${OTHER}`],
  // The pre-vault PIN hash is read and deleted where it is (plan §2.1).
  [`shroud.pin.${U}`, `shroud.pin.${U}`],
];
for (const [name, key] of logical) {
  check(accountKey(U, name) === key, `${name} is stored as ${key}, not ${accountKey(U, name)}`);
  const parsed = parseAccountKey(key);
  check(parsed?.userId === U && parsed.logicalName === name, `${key} round-trips to its account and name`);
}
check(accountKey(U.toUpperCase(), `shroud.identity.${U}`) === `shroud.a.${U}.identity.${U}`, "the id is lowercased");

for (const bad of ["../x", "", U.slice(1), `${U}.`, "shroud", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaz", `${U}.a.${U}`]) {
  check(throws(() => accountKey(bad, `shroud.pt.${HASH}`)), `accountKey must refuse the id "${bad}"`);
}
check(throws(() => accountKey(U, "shroud.theme")), "accountKey refuses a name that is not an account item");
check(throws(() => accountKey(U, "")), "accountKey refuses an empty name");
check(throws(() => accountKey(U, "shroud.session")), "the session pointer stays outside every namespace");

for (const notAccount of [
  "shroud.session",
  "shroud.last-active",
  "shroud.theme",
  "shroud.username-kdf",
  "shroud.legacy-pool",
  "transcription.locale",
  `shroud.a.${U}`,
  `shroud.a.${U}.`,
  `shroud.a.not-an-id.vault.x`,
  `shroud.identity.${U}`,
]) {
  check(parseAccountKey(notAccount) === null, `${notAccount} is not a namespaced account key`);
}
check(parseAccountKey(`shroud.a.${U}.old.1.pt.${HASH}`)?.userId === U, "items set aside stay their account's");

// Legacy names: the owner when the name says so, never a guess.
check(parseLegacyName(`shroud.identity.${U}`)?.userId === U, "a named legacy item says whose it is");
check(parseLegacyName(`shroud.pt.${HASH}`)?.userId === null, "a hashed one does not");
check(parseLegacyName("transcription.languageStats")?.userId === null, "nor the statistics");
check(parseLegacyName(`shroud.a.${U}.pt.${HASH}`) === null, "a namespaced key is not legacy");
check(parseLegacyName("shroud.token-hash") === null, "single slots are placed by the migration, not here");

/* --- clear per-account facts ---------------------------------------------------------------- */

storage.writeTokenHash(U, "hash-u");
storage.writeTokenHash(OTHER, "hash-o");
check(storage.readTokenHash(U) === "hash-u" && storage.readTokenHash(OTHER) === "hash-o", "one hash per account (P5)");
storage.writeDeviceAnchor(U, { username: " Ada ", deviceId: "d-u" });
storage.writeDeviceAnchor(OTHER, { username: "bob", deviceId: "d-o" });
check(storage.deviceAnchorFor("ADA")?.deviceId === "d-u", "anchor by username, whichever account (P6)");
check(storage.deviceAnchorFor("bob")?.userId === OTHER, "each account has its own");
check(storage.deviceAnchorFor("carol") === null, "none for a stranger");
memory.clear();

/* --- the vault's storage functions ----------------------------------------------------------- */

const secrets = await vault.derivePinSecrets("123456", new Uint8Array(16), 1000);
vault.createVault(U, { secrets, pepper: new Uint8Array(32).fill(7), guardId: "guard" }, new Uint8Array(32).fill(9));
check(memory.has(`shroud.a.${U}.vault.${U}`) && vault.hasVault(U), "the vault record lives in the namespace");

const pt = vault.vaultName("shroud.pt.", OTHER)!;
const aad = `${pt}#sender:${OTHER}`;
check(vault.vaultWrite(pt, "body", aad), "vaultWrite writes while open");
check(memory.has(accountKey(U, pt)) && !memory.has(pt), "into the namespace only");
check(vault.vaultRead(pt, aad) === "body", "vaultRead opens it under the same AAD");
check(vault.vaultRead(pt, pt) === null, "under another AAD it does not open");
check(vault.openFromStorage(pt, memory.get(accountKey(U, pt))!, aad) === "body", "the AAD is still the legacy name");

check(vault.vaultSet("transcription.languageStats", "{}"), "vaultSet still works");
check(vault.vaultHas("transcription.languageStats"), "vaultHas sees it");
check(vault.vaultRaw("transcription.languageStats")?.startsWith("e1.") === true, "vaultRaw returns the stored value");

memory.set(accountKey(OTHER, `shroud.identity.${OTHER}`), "e1.other");
memory.set(accountKey(OTHER, `shroud.token.${OTHER}`), "e1.other");
memory.set(accountKey(U, `shroud.token.${U}`), "e1.mine");
memory.set("shroud.theme", "dark");
memory.set(`shroud.peer-key.${HASH}`, "e1.pool");

check(vault.vaultHas(`shroud.identity.${OTHER}`, OTHER), "vaultHas with an explicit account");
check(vault.vaultRaw(`shroud.identity.${OTHER}`, OTHER) === "e1.other", "vaultRaw with an explicit account");
check(!vault.vaultHas(`shroud.identity.${OTHER}`), "not in the open account's namespace");

const mine = vault.vaultNames("shroud.");
check(mine.includes(pt) && mine.includes(`shroud.vault.${U}`) && mine.includes(`shroud.token.${U}`), "the open account's names");
check(!mine.includes(`shroud.identity.${OTHER}`) && !mine.includes(`shroud.token.${OTHER}`), "not another account's");
check(!mine.includes("shroud.theme") && !mine.includes(`shroud.peer-key.${HASH}`), "no browser item, no pool item");
check(vault.vaultNames("transcription.").join() === "transcription.languageStats", "names by prefix");
check(vault.vaultNames("shroud.", null).join() === `shroud.peer-key.${HASH}`, "null lists the legacy pool");

vault.vaultRemove(pt);
check(!memory.has(accountKey(U, pt)), "vaultRemove removes the open account's item");
vault.vaultRemove(`shroud.identity.${OTHER}`, OTHER);
check(!memory.has(accountKey(OTHER, `shroud.identity.${OTHER}`)), "vaultRemove with an explicit account");

/* --- legacy copies (plan §5.1 principle 5, §5.4) --------------------------------------------- */

// A hashed name under this vault's name key is this account's, wherever it is stored.
const preview = vault.vaultName("shroud.preview.", `${U}.${OTHER}`)!;
check(vault.vaultSet(preview, "old"), "a preview");
memory.set(preview, memory.get(accountKey(U, preview))!);
memory.delete(accountKey(U, preview));
check(vault.vaultGet(preview) === "old", "a read finds the legacy copy");
check(memory.has(accountKey(U, preview)) && !memory.has(preview), "and moves it into the namespace");

memory.set(preview, memory.get(accountKey(U, preview))!);
check(vault.vaultSet(preview, "new") && !memory.has(preview), "a write drops the legacy twin");
memory.set(preview, "e1.stale");
vault.vaultRemove(preview);
check(!memory.has(preview) && !memory.has(accountKey(U, preview)), "a removal drops both");

// The statistics have one legacy name for every account: only a copy that opens is ours.
memory.set("transcription.languageStats", "e1.someone-elses");
check(vault.vaultSet("transcription.languageStats", "{}"), "our statistics");
check(memory.get("transcription.languageStats") === "e1.someone-elses", "another account's legacy copy stays");
vault.vaultRemove("transcription.languageStats");
check(memory.get("transcription.languageStats") === "e1.someone-elses", "even on removal");
check(vault.vaultGet("transcription.languageStats") === null, "and is not read as ours");

// Another account's named item is never taken for ours.
memory.set(`shroud.identity.${OTHER}`, "e1.theirs");
check(vault.vaultRaw(`shroud.identity.${OTHER}`, U) === null, "a legacy item named for another account is not ours");
check(memory.get(`shroud.identity.${OTHER}`) === "e1.theirs", "and stays where it is");

/* --- locked ---------------------------------------------------------------------------------- */

vault.closeVault();
check(vault.vaultRead(`shroud.token.${U}`, `shroud.token.${U}`) === null, "nothing opens while locked");
check(!vault.vaultWrite(`shroud.token.${U}`, "x", `shroud.token.${U}`), "nothing is written while locked");
check(vault.vaultHas(`shroud.token.${U}`, U), "an explicit account still works while locked");
check(vault.vaultNames("shroud.token.").length === 0, "locked, with no account named, only the pool is listed");
check(memory.get("shroud.theme") === "dark", "browser items untouched");

/* --- a replaced vault drops what it sealed ---------------------------------------------------- */

memory.set(accountKey(U, "shroud.device-anchor"), JSON.stringify({ username: "ada", deviceId: "d" }));
vault.createVault(U, { secrets, pepper: new Uint8Array(32).fill(8), guardId: "guard-2" }, new Uint8Array(32).fill(9));
check(!memory.has(accountKey(U, `shroud.token.${U}`)), "sealed under the replaced key: gone");
check(memory.has(accountKey(U, "shroud.device-anchor")), "clear facts stay");
check(memory.has(accountKey(OTHER, `shroud.token.${OTHER}`)), "another account is untouched");
