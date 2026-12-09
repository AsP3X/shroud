/*
 * Writes `src/storageMigration.fixtures.json`: localStorage and media database dumps made by the
 * real code of a build from before per-account storage (docs/web-account-storage-plan.md, step 3), so the migration
 * test proves that ciphertext written by that build still opens after the move.
 *
 * It must run against that build's sources, not the current ones:
 *
 *   tmp=$(mktemp -d) && git archive f8f72206 web/src | tar -x -C "$tmp"
 *   ln -s "$PWD/node_modules" "$tmp/web/node_modules"
 *   cp scripts/legacyStorageFixtures.ts "$tmp/web/src/"
 *   for s in signed-in kept kept-then-b mixed-no-note; do
 *     node node_modules/esbuild/bin/esbuild "$tmp/web/src/legacyStorageFixtures.ts" --bundle \
 *       --platform=node --format=esm --external:onnxruntime-node --outfile="$tmp/gen.mjs" &&
 *     SCENARIO=$s node --no-warnings --experimental-webstorage \
 *       --localstorage-file="$tmp/$s.ls" "$tmp/gen.mjs" > "$tmp/$s.json"
 *   done
 *
 * and then merging the four outputs into one object keyed by scenario. Each scenario runs in its
 * own process, so no module state leaks between them.
 */

import "fake-indexeddb/auto";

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

const A = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const P = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const Q = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee";
const words = (last: string) => Array.from({ length: 11 }, () => "abandon").concat(last);
// Valid BIP39 test vectors.
const PHRASE: Record<string, string[]> = {
  [A]: words("about"),
  [B]: "legal winner thank year wave sausage worth useful legal winner thank yellow".split(" "),
};
const PIN: Record<string, string> = { [A]: "111111", [B]: "222222" };
const TOKEN: Record<string, string> = { [A]: "token-A", [B]: "token-B" };

const b64 = (bytes: Uint8Array) => btoa(String.fromCharCode(...bytes));
let guardCount = 0;
const peppers: Record<string, string> = {};
let peerKey = "";
function reply(status: number, body: unknown): Response {
  return new Response(status === 204 ? null : JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
  const url = String(input);
  if (url.endsWith("/pin-guard")) {
    guardCount++;
    const id = `guard-${guardCount}`;
    peppers[id] = b64(new Uint8Array(32).fill(guardCount));
    return reply(201, { guard_id: id, pepper: peppers[id], max_attempts: 10 });
  }
  if (url.includes("/keys/identity/")) {
    return reply(200, { user_id: P, device_id: "d", registration_id: 1, identity_key: peerKey });
  }
  if (url.endsWith("/users/me/contact-names")) {
    return init?.method === "PUT" ? reply(200, { version: 1 }) : reply(200, { sealed: null, version: 0 });
  }
  if (url.includes("/sealed-name")) return reply(204, null);
  return reply(404, {});
}) as typeof fetch;

const { bytesToB64 } = await import("./crypto/bytes");
const { establish } = await import("./crypto/identity");
const { initiateAsSender } = await import("./crypto/ratchet");
const { loadIdentity, saveIdentity } = await import("./crypto/store");
const { setPin } = await import("./crypto/vaultAccess");
const { saveRatchet } = await import("./crypto/messageCrypto");
const { savePlaintext, savePreview } = await import("./crypto/plaintextCache");
const { peerIdentityPublic } = await import("./crypto/peerIdentity");
const { rememberContactName, syncContactNames } = await import("./contactNames");
const { record } = await import("./voice/language");
const { saveMediaBlob } = await import("./crypto/mediaCache");
const { clearSession, lockNow, saveSession } = await import("./session");

const peer = establish(Array.from({ length: 11 }, () => "zoo").concat("wrong"), P, 1);
peerKey = bytesToB64(peer.agreementPublic);

/** What the test needs to check an account's items after the move. */
type Expect = {
  pin: string;
  guard: string;
  pepper: string;
  phrase: string[];
  peer: string;
  /** Message id → [sender, body]. */
  bodies: Record<string, [string, string]>;
  preview: string;
  contactName: string;
  stats: string;
  /** Media id (as `saveMediaBlob` took it) → its bytes, as text. */
  media: Record<string, string>;
};
const expect: Record<string, Expect> = {};

/** Login, first PIN and a few messages of `user` with peer P, through the real code paths. */
async function account(user: string, n: number): Promise<void> {
  saveSession({ token: TOKEN[user], user: { id: user, username: `user_${n}`, share_code: `share${n}` }, device: { id: `device-${n}` } });
  saveIdentity(establish(PHRASE[user], user, 2));
  await setPin(user, PIN[user]);
  saveRatchet(user, P, initiateAsSender(loadIdentity(user)!.agreementPrivate, peer.agreementPublic));
  const fromPeer = `${n}1111111-1111-4111-8111-111111111111`.slice(0, 36);
  const mine = `${n}2222222-2222-4222-8222-222222222222`.slice(0, 36);
  const fromQ = `${n}3333333-3333-4333-8333-333333333333`.slice(0, 36);
  savePlaintext(fromPeer, P, `body ${n} from peer`);
  savePlaintext(mine, user, `body ${n} of mine`);
  // A sender this account has no chat or contact with: only the plaintext names it.
  savePlaintext(fromQ, Q, `body ${n} from a stranger`);
  savePreview(user, P, { id: mine, text: `body ${n} of mine`, at: "2026-11-01T10:00:00.000Z", isMine: true });
  await peerIdentityPublic(TOKEN[user], P);
  await syncContactNames(
    TOKEN[user],
    user,
    `user_${n}`,
    [{ user_id: P, sealed_name: null } as unknown as Parameters<typeof syncContactNames>[3][number]],
    loadIdentity(user),
  );
  rememberContactName(user, P, `peer_of_${n}`);
  record(n === 1 ? "de" : "fr", P, 1);
  const media: Record<string, string> = {
    [`sealed:${fromPeer}`]: `photo ${n} from peer`,
    [mine]: `voice ${n} of mine`,
  };
  for (const [id, text] of Object.entries(media)) await saveMediaBlob(id, new TextEncoder().encode(text));
  const guard = `guard-${guardCount}`;
  expect[user] = {
    pin: PIN[user],
    guard,
    pepper: peppers[guard],
    phrase: PHRASE[user],
    peer: P,
    bodies: {
      [fromPeer]: [P, `body ${n} from peer`],
      [mine]: [user, `body ${n} of mine`],
      [fromQ]: [Q, `body ${n} from a stranger`],
    },
    preview: `body ${n} of mine`,
    contactName: `peer_of_${n}`,
    stats: n === 1 ? "de" : "fr",
    media,
  };
}

/** Every entry of the shared media database, key and sealed bytes in base64. */
async function mediaDump(): Promise<[string, string][]> {
  const db = await new Promise<IDBDatabase>((resolve, reject) => {
    const req = indexedDB.open("shroud-media");
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
  const store = db.transaction("blobs", "readonly").objectStore("blobs");
  const [keys, values] = await Promise.all(
    [store.getAllKeys(), store.getAll()].map(
      (req) => new Promise<unknown[]>((resolve, reject) => {
        req.onsuccess = () => resolve(req.result as unknown[]);
        req.onerror = () => reject(req.error);
      }),
    ),
  );
  db.close();
  return keys.map((key, i) => [String(key), b64(new Uint8Array(values[i] as ArrayBuffer))]);
}

/** An entry an even older build cached before the vault existed: in the clear, under its id. */
async function clearEntry(): Promise<void> {
  const db = await new Promise<IDBDatabase>((resolve, reject) => {
    const req = indexedDB.open("shroud-media", 1);
    req.onupgradeneeded = () => req.result.createObjectStore("blobs");
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
  const tx = db.transaction("blobs", "readwrite");
  tx.objectStore("blobs").put(new TextEncoder().encode("clear old voice").buffer, "99999999-9999-4999-8999-999999999999");
  await new Promise((resolve) => (tx.oncomplete = resolve));
  db.close();
}

const scenario = (globalThis as { process?: { env?: Record<string, string> } }).process?.env?.SCENARIO;
switch (scenario) {
  case "signed-in":
    await account(A, 1);
    lockNow();
    break;
  case "kept":
    await account(A, 1);
    clearSession();
    break;
  case "kept-then-b":
    await account(A, 1);
    clearSession();
    await account(B, 2);
    lockNow();
    break;
  case "mixed-no-note":
    // A build from before the reload on "Use a different account": B signed in over A's session.
    await account(A, 1);
    await account(B, 2);
    lockNow();
    break;
  default:
    throw new Error(`unknown SCENARIO ${scenario}`);
}

await clearEntry();
console.log(JSON.stringify({ storage: [...memory.entries()], media: await mediaDump(), accounts: expect }));
