/**
 * The one door to account storage (docs/web-account-storage-plan.md, step 2): storage keys come
 * from `accountKey`, read back with `parseAccountKey`, and the vault's storage functions are the
 * only code that touches an account item in localStorage. Until step 3, every key is the legacy
 * name, so nothing a browser stored moves.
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

const { accountKey, parseAccountKey } = await import("./accountStorage");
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

// Every logical name of plan §3.3 that exists today, plus the pre-vault names and the PIN hash.
const named = [
  `shroud.vault.${U}`,
  `shroud.identity.${U}`,
  `shroud.token.${U}`,
  `shroud.contact-names.${U}`,
  `shroud.contact-names.published.${U}`,
  `shroud.pin.${U}`,
];
const unnamed = [
  `shroud.pt.${HASH}`,
  `shroud.preview.${HASH}`,
  `shroud.ratchet.${HASH}`,
  `shroud.peer-key.${HASH}`,
  `shroud.boxauth.${HASH}`,
  "transcription.languageStats",
  `shroud.pt.${OTHER}`,
  `shroud.preview.${U}.${OTHER}`,
  `shroud.ratchet.${U}.${OTHER}`,
];

for (const name of named) {
  const key = accountKey(U, name);
  check(key === name, `${name}: the key is still the legacy name`);
  const parsed = parseAccountKey(key);
  check(parsed?.logicalName === name, `${name}: round-trips its logical name`);
  check(parsed?.userId === U, `${name}: the name says whose it is`);
}
for (const name of unnamed) {
  const key = accountKey(U, name);
  check(key === name, `${name}: the key is still the legacy name`);
  const parsed = parseAccountKey(key);
  check(parsed?.logicalName === name, `${name}: round-trips its logical name`);
  check(parsed?.userId === null, `${name}: a legacy name with no owner says so, and never guesses one`);
}
check(accountKey(U.toUpperCase(), `shroud.identity.${U}`) === `shroud.identity.${U}`, "the id is lowercased");

for (const bad of ["../x", "", U.slice(1), `${U}.`, "shroud", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaz"]) {
  check(throws(() => accountKey(bad, `shroud.pt.${HASH}`)), `accountKey must refuse the id "${bad}"`);
}
check(throws(() => accountKey(U, "shroud.theme")), "accountKey refuses a name that is not an account item");
check(throws(() => accountKey(U, "")), "accountKey refuses an empty name");

for (const browserItem of [
  "shroud.session",
  "shroud.last-active",
  "shroud.theme",
  "shroud.logo",
  "shroud.lock-on-hidden",
  "shroud.notifications",
  "shroud.username-kdf",
  "transcription.locale",
  "transcription.model",
  "shroud.token-hash",
  "shroud.device-anchor",
  "shroud.awaiting-phrase",
  "shroud.wipe-pending",
  "unrelated",
]) {
  check(parseAccountKey(browserItem) === null, `${browserItem} is not an item the vault stores`);
}
check(parseAccountKey(`shroud.token.not-an-id`)?.userId === null, "a malformed id is no owner");

/* --- the vault's storage functions ----------------------------------------------------------- */

const secrets = await vault.derivePinSecrets("123456", new Uint8Array(16), 1000);
vault.createVault(U, { secrets, pepper: new Uint8Array(32).fill(7), guardId: "guard" }, new Uint8Array(32).fill(9));
check(memory.has(`shroud.vault.${U}`), "the vault record keeps its name");

const pt = vault.vaultName("shroud.pt.", OTHER)!;
const aad = `${pt}#sender:${OTHER}`;
check(vault.vaultWrite(pt, "body", aad), "vaultWrite writes while open");
check(vault.vaultRead(pt, aad) === "body", "vaultRead opens it under the same AAD");
check(vault.vaultRead(pt, pt) === null, "under another AAD it does not open");
check(vault.vaultGet(pt) === null, "vaultGet uses the name as AAD");
check(vault.openFromStorage(pt, memory.get(pt)!, aad) === "body", "the stored value is today's sealed format");

check(vault.vaultSet("transcription.languageStats", "{}"), "vaultSet still works");
check(vault.vaultHas("transcription.languageStats"), "vaultHas sees it");
check(vault.vaultRaw("transcription.languageStats")?.startsWith("e1.") === true, "vaultRaw returns the stored value");

memory.set(`shroud.identity.${OTHER}`, "e1.other");
memory.set(`shroud.token.${OTHER}`, "e1.other");
memory.set(`shroud.token.${U}`, "e1.mine");
memory.set("shroud.theme", "dark");
memory.set("shroud.token-hash", "hash");

check(vault.vaultHas(`shroud.identity.${OTHER}`, OTHER), "vaultHas with an explicit account");
check(vault.vaultRaw(`shroud.identity.${OTHER}`, OTHER) === "e1.other", "vaultRaw with an explicit account");

const mine = vault.vaultNames("shroud.");
check(mine.includes(pt) && mine.includes(`shroud.vault.${U}`) && mine.includes(`shroud.token.${U}`), "the open account's names");
check(!mine.includes(`shroud.identity.${OTHER}`) && !mine.includes(`shroud.token.${OTHER}`), "not another account's");
check(!mine.includes("shroud.theme") && !mine.includes("shroud.token-hash"), "no browser or clear single-slot items");
check(vault.vaultNames("transcription.").join() === "transcription.languageStats", "names by prefix");
const pool = vault.vaultNames("shroud.token.", null);
check(pool.join() === `shroud.token.${OTHER},shroud.token.${U}`, "null lists every account's, in storage order");

vault.vaultRemove(pt);
check(!memory.has(pt), "vaultRemove removes the open account's item");
vault.vaultRemove(`shroud.identity.${OTHER}`, OTHER);
check(!memory.has(`shroud.identity.${OTHER}`), "vaultRemove with an explicit account");

vault.closeVault();
check(vault.vaultRead(`shroud.token.${U}`, `shroud.token.${U}`) === null, "nothing opens while locked");
check(!vault.vaultWrite(`shroud.token.${U}`, "x", `shroud.token.${U}`), "nothing is written while locked");
check(vault.vaultNames("shroud.token.").length === 2, "locked, with no account named, the names are today's pool");
vault.vaultRemove(`shroud.token.${OTHER}`);
check(!memory.has(`shroud.token.${OTHER}`), "locked, a remove still reaches today's name");
check(memory.get("shroud.theme") === "dark" && memory.get("shroud.token-hash") === "hash", "browser items untouched");
