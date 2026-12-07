/**
 * What the web client writes to localStorage, name by name and in order, for a scripted session
 * run through the real code paths: login, first PIN, a ratchet, a preview, a message body, a
 * pinned peer key, contact names, language statistics, lock, unlock, deletions, "Clear local
 * cache", "Forgot PIN" and a sign-out that keeps the chats; then a browser from before the vault
 * sealed on its first unlock.
 *
 * Every write and delete is logged and compared with `storageNames.snapshot.json`. It was
 * recorded at `3b9a820a`, before account storage went through one door
 * (docs/web-account-storage-plan.md, step 2), and re-recorded when each account got its own
 * namespace (step 3): the names changed then, the values and their AADs did not. Hashed names are
 * numbered by first appearance; sealed values must still open under their logical (legacy) name
 * as AAD. A key that matches no allow-listed kind fails the run: a new kind of account item needs
 * a decision in the plan first.
 *
 * Run `node scripts/selftest.mjs storageNames`. To re-record after a deliberate change, run it
 * with `SHROUD_RECORD_SNAPSHOT=1` in the environment of the bundled script.
 */

import snapshot from "./storageNames.snapshot.json";

const log: string[] = [];
let describeValue: (key: string, value: string) => string = (_key, value) => value;

function loggedStorage(map: Map<string, string>, logged: boolean): Storage {
  return {
    getItem: (key: string) => (map.has(key) ? map.get(key)! : null),
    setItem: (key: string, value: string) => {
      map.set(key, String(value));
      if (logged) log.push(`set ${normalizeKey(key)} = ${describeValue(key, String(value))}`);
    },
    removeItem: (key: string) => {
      const had = map.delete(key);
      if (logged && had) log.push(`remove ${normalizeKey(key)}`);
    },
    key: (index: number) => [...map.keys()][index] ?? null,
    get length() {
      return map.size;
    },
    clear: () => map.clear(),
  };
}

const memory = new Map<string, string>();
Object.defineProperty(globalThis, "localStorage", { value: loggedStorage(memory, true), configurable: true });
Object.defineProperty(globalThis, "sessionStorage", { value: loggedStorage(new Map(), false), configurable: true });
Object.defineProperty(globalThis, "window", { value: globalThis, configurable: true });

const hashes = new Map<string, string>();
function normalizeKey(key: string): string {
  return key.replace(/[0-9a-f]{64}/g, (hex) => {
    if (!hashes.has(hex)) hashes.set(hex, `<h${hashes.size + 1}>`);
    return hashes.get(hex)!;
  });
}

/* A stand-in server: PIN guard, the peer's identity key, and the contact-name endpoints. */
const b64 = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes));
const guards = new Map<string, { verifier: string; pepper: string }>();
let guardCount = 0;
let peerIdentityKey = "";
function reply(status: number, body: unknown): Response {
  return new Response(status === 204 ? null : JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
async function sha256b64(value: string): Promise<string> {
  const raw = Uint8Array.from(atob(value), (c) => c.charCodeAt(0));
  return b64(new Uint8Array(await crypto.subtle.digest("SHA-256", raw)));
}
globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  const url = String(input);
  const body = JSON.parse(String(init?.body ?? "{}")) as Record<string, string>;
  if (url.endsWith("/pin-guard")) {
    guardCount++;
    const id = `guard-${guardCount}`;
    const pepper = b64(new Uint8Array(32).fill(guardCount));
    guards.set(id, { verifier: body.verifier, pepper });
    return reply(201, { guard_id: id, pepper, max_attempts: 10 });
  }
  if (url.endsWith("/pin-guard/unlock")) {
    const guard = guards.get(body.guard_id);
    if (!guard) return reply(410, { error: { code: "PIN_GUARD_GONE", message: "gone" } });
    if ((await sha256b64(body.auth_key)) === guard.verifier) return reply(200, { pepper: guard.pepper });
    return reply(403, { error: { code: "PIN_INCORRECT", message: "Wrong PIN." } });
  }
  if (url.includes("/keys/identity/")) {
    return reply(200, { user_id: PEER, device_id: "d", registration_id: 1, identity_key: peerIdentityKey });
  }
  if (url.endsWith("/users/me/contact-names")) {
    return init?.method === "PUT" ? reply(200, { version: 1 }) : reply(200, { sealed: null, version: 0 });
  }
  if (url.includes("/sealed-name")) return reply(204, null);
  return reply(404, {});
}) as typeof fetch;

const { bytesToB64 } = await import("./crypto/bytes");
const { establish, serializeIdentity } = await import("./crypto/identity");
const { initiateAsSender } = await import("./crypto/ratchet");
const { saveIdentity, loadIdentity } = await import("./crypto/store");
const { openFromStorage, isVaultOpen } = await import("./crypto/vault");
const { clearPin, setPin, unlockWithPin } = await import("./crypto/vaultAccess");
const { deleteRatchet, loadRatchet, saveRatchet } = await import("./crypto/messageCrypto");
const plaintext = await import("./crypto/plaintextCache");
const { markPeerKeyVerified, peerIdentityPublic } = await import("./crypto/peerIdentity");
const { contactName, forgetContactName, rememberContactName, syncContactNames } = await import("./contactNames");
const { history, record } = await import("./voice/language");
const { clearSession, loadSession, lockNow, saveSession } = await import("./session");
const { parseAccountKey } = await import("./accountStorage");
const { migrateOnLoad } = await import("./storageMigration");

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

const ME = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const PEER = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const OTHER = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
const MESSAGE = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
const SECOND_MESSAGE = "c2c2c2c2-cccc-4ccc-8ccc-cccccccccccc";
const OLD_MESSAGE = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const TOKEN = "token-ABC";
const phrase = Array.from({ length: 11 }, () => "abandon").concat("about");
const peerIdentity = establish(Array.from({ length: 11 }, () => "zoo").concat("wrong"), PEER, 1);
peerIdentityKey = bytesToB64(peerIdentity.agreementPublic);

/** Kinds whose plaintext changes from run to run (random keys inside). */
const RANDOM_PLAINTEXT = [/^shroud\.identity\./, /^shroud\.ratchet\./];

describeValue = (storageKey, value) => {
  // The AAD is the logical name, whatever namespace the item is stored in.
  const key = parseAccountKey(storageKey)?.logicalName ?? storageKey;
  if (value.startsWith("e1.")) {
    if (!isVaultOpen()) return "sealed (vault locked)";
    const random = RANDOM_PLAINTEXT.some((re) => re.test(key));
    for (const [aad, label] of [
      [key, "name"],
      [`${key}#sender:${ME}`, `name#sender:${ME}`],
      [`${key}#sender:${PEER}`, `name#sender:${PEER}`],
    ] as const) {
      const opened = openFromStorage(key, value, aad);
      if (opened !== null) return `sealed aad=${label}${random ? "" : ` ${opened}`}`;
    }
    return "sealed, opens under no known AAD";
  }
  if (key.startsWith("shroud.vault.")) {
    const parsed = JSON.parse(value) as Record<string, unknown>;
    return `vault record v=${parsed.v} iter=${parsed.iter} len=${parsed.len} guard=${parsed.guard} fields=${Object.keys(parsed).sort().join(",")}`;
  }
  if (RANDOM_PLAINTEXT.some((re) => re.test(key))) return "clear, random content";
  if (/^\d{13}$/.test(value)) return "<time>";
  if (/^\d{4}-\d\d-\d\dT[\d:.]+Z$/.test(value)) return "<iso time>";
  return value;
};

/** Every name today's code may write. Anything else is a kind nobody decided about. */
const ID = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
const ALLOWED: RegExp[] = [
  // One namespace per account (plan §3.3).
  new RegExp(`^shroud\\.a\\.${ID}\\.(vault|identity|token|contact-names|contact-names\\.published)\\.${ID}$`),
  new RegExp(`^shroud\\.a\\.${ID}\\.(pt|preview|ratchet|peer-key)\\.[0-9a-f]{64}$`),
  new RegExp(`^shroud\\.a\\.${ID}\\.pt\\.${ID}$`),
  new RegExp(`^shroud\\.a\\.${ID}\\.(preview|ratchet)\\.${ID}(\\.${ID})?$`),
  new RegExp(`^shroud\\.a\\.${ID}\\.(token-hash|device-anchor|kept|transcription\\.languageStats)$`),
  /^shroud\.legacy-pool$/,
  // The legacy layout: what an older build left, before the first load moves it.
  /^shroud\.vault\.[0-9a-f-]{36}$/,
  /^shroud\.identity\.[0-9a-f-]{36}$/,
  /^shroud\.token\.[0-9a-f-]{36}$/,
  /^shroud\.contact-names\.(published\.)?[0-9a-f-]{36}$/,
  /^shroud\.(pt|preview|ratchet|peer-key)\.[0-9a-f]{64}$/,
  // Pre-vault names in the clear, sealed under hashed names by the first unlock.
  /^shroud\.pt\.[0-9a-f-]{36}$/,
  /^shroud\.(preview|ratchet)\.[0-9a-f-]{36}(\.[0-9a-f-]{36})?$/,
  /^shroud\.pin\.[0-9a-f-]{36}$/,
  /^transcription\.languageStats$/,
  /^shroud\.(session|last-active|token-hash|device-anchor|awaiting-phrase|wipe-pending)$/,
  /^shroud\.(lock-on-hidden|theme|logo|notifications|linkPreviews|alwaysRelayCalls|centerStage|screenQuality|username-kdf)$/,
  /^transcription\.(locale|model)$/,
];

function stage(name: string): void {
  log.push(`-- ${name}`);
  const keys = [...memory.keys()].map(normalizeKey).sort();
  log.push(`   keys: ${keys.join(" ")}`);
  for (const key of memory.keys()) {
    check(ALLOWED.some((re) => re.test(key)), `"${key}" is not an allow-listed storage name`);
  }
}

/* --- 1. A new login on this browser, through its first PIN ---------------------------------- */

saveSession({ token: TOKEN, user: { id: ME, username: "me_user", share_code: "share" }, device: { id: "device-1" } });
saveIdentity(establish(phrase, ME, 2));
await setPin(ME, "123456");
check(isVaultOpen(ME), "the first PIN opens the vault");
stage("login and first PIN");

/* --- 2. Using the app ------------------------------------------------------------------------ */

const theirs = establish(Array.from({ length: 11 }, () => "zoo").concat("wrong"), PEER, 1);
saveRatchet(ME, PEER, initiateAsSender(loadIdentity(ME)!.agreementPrivate, theirs.agreementPublic));
plaintext.savePlaintext(MESSAGE, PEER, "hello from peer");
plaintext.savePlaintext(SECOND_MESSAGE, ME, "hello back");
plaintext.savePreview(ME, PEER, { id: SECOND_MESSAGE, text: "hello back", at: "2026-12-03T10:00:00.000Z", isMine: true });
await peerIdentityPublic(TOKEN, PEER);
markPeerKeyVerified(PEER);
await syncContactNames(
  TOKEN,
  ME,
  "me_user",
  [{ user_id: PEER, sealed_name: null } as unknown as Parameters<typeof syncContactNames>[3][number]],
  loadIdentity(ME),
);
rememberContactName(ME, PEER, "peer_name");
record("de", PEER, 1);
check(plaintext.loadPlaintext(MESSAGE, PEER) === "hello from peer", "the body opens for its sender");
check(contactName(ME, PEER) === "peer_name", "the contact name is stored");
log.push(`   cacheStats: ${JSON.stringify(plaintext.cacheStats())}`);
stage("using the app");

/* --- 3. Lock and unlock ---------------------------------------------------------------------- */

lockNow();
check(!isVaultOpen(), "locked");
check(plaintext.loadPlaintext(MESSAGE, PEER) === null, "nothing opens while locked");
stage("locked");
check((await unlockWithPin(ME, "123456")).ok, "the PIN unlocks");
check(plaintext.loadPlaintext(MESSAGE, PEER) === "hello from peer", "the body opens again");
check(loadRatchet(ME, PEER) !== null, "the ratchet opens again");
check(Object.keys(history(PEER)).join() === "de", "the statistics open again");
stage("unlocked");

/* --- 4. Deleting ----------------------------------------------------------------------------- */

plaintext.redactPreviewsFor(ME, SECOND_MESSAGE);
plaintext.forgetPlaintext(MESSAGE);
deleteRatchet(ME, PEER);
forgetContactName(ME, PEER);
log.push(`   cacheStats: ${JSON.stringify(plaintext.cacheStats())}`);
plaintext.replacePreview(ME, PEER, null);
plaintext.savePlaintext(OLD_MESSAGE, PEER, "kept until the cache is cleared");
plaintext.savePreview(ME, PEER, { id: OLD_MESSAGE, text: "kept", at: "2026-12-03T11:00:00.000Z", isMine: false });
plaintext.clearCache();
log.push(`   cacheStats: ${JSON.stringify(plaintext.cacheStats())}`);
stage("deleted");

/* --- 5. "Forgot PIN" and a sign-out that keeps the chats ------------------------------------ */

clearPin(ME);
// Another account's sealed token and identity: the sign-out leaves both (plan P11 fixed).
memory.set(`shroud.a.${OTHER}.token.${OTHER}`, "e1.AAAA");
memory.set(`shroud.a.${OTHER}.identity.${OTHER}`, "e1.BBBB");
clearSession();
check(loadSession() === null, "signed out");
stage("forgot PIN, then signed out with kept chats");

/* --- 6. A browser from before the vault, sealed on its first unlock ------------------------- */

memory.clear();
log.push("== pre-vault browser");
async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
const seed: [string, string][] = [
  ["shroud.session", JSON.stringify({ token: TOKEN, user: { id: ME, username: "me_user", share_code: "x" }, device: { id: "d" } })],
  ["shroud.last-active", String(Date.now())],
  [`shroud.identity.${ME}`, serializeIdentity(establish(phrase, ME, 2))],
  [`shroud.pin.${ME}`, JSON.stringify({ salt: "ab", hash: await sha256Hex("ab:654321") })],
  [`shroud.pin.${OTHER}`, JSON.stringify({ salt: "cd", hash: "other" })],
  [`shroud.pt.${OLD_MESSAGE}`, JSON.stringify({ t: "text", c: "old body" })],
  [`shroud.preview.${ME}.${PEER}`, JSON.stringify({ id: OLD_MESSAGE, text: "old", at: "2026-09-01T00:00:00.000Z", isMine: false })],
  [`shroud.preview.${OTHER}.${PEER}`, JSON.stringify({ text: "theirs", at: "2026-09-01T00:00:00.000Z", isMine: false })],
  [`shroud.preview.${ME}`, JSON.stringify({ text: "no peer", at: "2026-09-01T00:00:00.000Z", isMine: false })],
  [`shroud.ratchet.${ME}.${PEER}`, JSON.stringify({ old: "ratchet" })],
  [`shroud.ratchet.${OTHER}.${PEER}`, JSON.stringify({ old: "theirs" })],
  ["transcription.languageStats", JSON.stringify({ "*": { en: 2 } })],
  [`shroud.contact-names.${ME}`, JSON.stringify({ [PEER]: "peer_name" })],
  [`shroud.contact-names.published.${ME}`, JSON.stringify({ [PEER]: "fingerprint" })],
  [`shroud.identity.${OTHER}`, JSON.stringify({ other: "clear" })],
];
for (const [key, value] of seed) memory.set(key, value);
stage("seeded");
// What a page load does first.
migrateOnLoad();
stage("loaded");
check((await unlockWithPin(ME, "654321")).ok, "the legacy PIN unlocks and creates the vault");
stage("first unlock sealed it");

/* --- Compare --------------------------------------------------------------------------------- */

const recorded = snapshot as string[];
const env = (globalThis as { process?: { env?: Record<string, string | undefined> } }).process?.env;
if (env?.SHROUD_RECORD_SNAPSHOT) {
  console.log(JSON.stringify(log, null, 2));
} else {
  for (let i = 0; i < Math.max(recorded.length, log.length); i++) {
    if (recorded[i] !== log[i]) {
      throw new Error(`storage differs from the snapshot at line ${i + 1}:\n  was: ${recorded[i]}\n  now: ${log[i]}`);
    }
  }
}
