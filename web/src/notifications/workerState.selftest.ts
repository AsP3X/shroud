/**
 * Who is signed in, mirrored for the service worker (docs/web-account-storage-plan.md step 8):
 * a login says so, signing out with the chats kept unsays it, so the kept account's pushes show
 * only a neutral line.
 * Run: npx esbuild src/notifications/workerState.selftest.ts --bundle --platform=node --format=esm | node --input-type=module
 */
import "fake-indexeddb/auto";

Object.defineProperty(globalThis, "window", { value: globalThis, configurable: true });

const entries = new Map<string, string>();
let cacheExists = false;
Object.defineProperty(globalThis, "caches", {
  value: {
    has: async (name: string) => name === "shroud.worker-state" && cacheExists,
    delete: async (name: string) => {
      if (name !== "shroud.worker-state") return false;
      cacheExists = false;
      entries.clear();
      return true;
    },
    open: async (name: string) => {
      if (name === "shroud.worker-state") cacheExists = true;
      return {
        put: async (path: string, response: Response) => void entries.set(path, await response.text()),
        match: async (path: string) => (entries.has(path) ? new Response(entries.get(path)) : undefined),
        delete: async (path: string) => entries.delete(path),
      };
    },
  },
  configurable: true,
});

const session = await import("../session");
const vault = await import("../crypto/vault");

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

const B = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
/** Lets the write the session started finish; it must not write anything itself. */
const settle = () => new Promise((resolve) => setTimeout(resolve, 20));

// A login tells the worker which account is signed in.
session.saveSession({ token: "t-b", user: { id: B, username: "b", share_code: "s" }, device: { id: "d" } } as never);
await settle();
check(entries.get("/signed-in") === B, `a login tells the worker: ${entries.get("/signed-in")}`);

// Signing out with the chats kept (Forgot PIN, 14 idle days, …): nobody is signed in any more.
const secrets = await vault.derivePinSecrets("123456", undefined, 1000);
vault.createVault(B, { secrets, pepper: new Uint8Array(32), guardId: "g" }, new Uint8Array(32).fill(7));
session.clearSession();
await settle();
check(!cacheExists, "signing out tells the worker nobody is signed in");

// The same sign-out notes, for this tab, that B waits for its phrase: a reload must not open
// another signed-in account instead (docs/web-account-switching-plan.md §3). B's login ends it.
check(sessionStorage.getItem(session.PHRASE_PENDING_KEY) === B, "this tab waits for B's phrase");
session.saveSession({ token: "t-b2", user: { id: B, username: "b", share_code: "s" }, device: { id: "d" } } as never);
check(sessionStorage.getItem(session.PHRASE_PENDING_KEY) === null, "B signed in again: nothing waits");

console.log("worker state selftest ok");
