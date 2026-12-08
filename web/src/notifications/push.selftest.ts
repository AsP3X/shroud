/**
 * One push subscription per browser, shared by every account kept here
 * (docs/web-account-storage-plan.md §7.4, step 6): nothing done for one account cancels it in the
 * browser while another account is here, and a refusal because another account holds it says so.
 * Run: npx esbuild src/notifications/push.selftest.ts --bundle --platform=node --format=esm | node --input-type=module
 */

const memory = new Map<string, string>();
Object.defineProperty(globalThis, "localStorage", {
  value: {
    getItem: (key: string) => (memory.has(key) ? memory.get(key)! : null),
    setItem: (key: string, value: string) => void memory.set(key, value),
    removeItem: (key: string) => void memory.delete(key),
    key: (index: number) => [...memory.keys()][index] ?? null,
    get length() {
      return memory.size;
    },
  },
  configurable: true,
});
Object.defineProperty(globalThis, "window", {
  value: { addEventListener() {}, removeEventListener() {}, PushManager: class {} },
  configurable: true,
});
Object.defineProperty(globalThis, "Notification", {
  value: { permission: "granted", requestPermission: async () => "granted" },
  configurable: true,
});

/** The server's push key, and the browser's one subscription made for it. */
const SERVER_KEY = new Uint8Array(65).fill(4);
const serverKeyB64Url = Buffer.from(SERVER_KEY).toString("base64url");
let subscribed = true;
let unsubscribed = 0;
let updated = 0;
let registered = true;
let registerCalls = 0;
const subscription = {
  options: { applicationServerKey: SERVER_KEY.buffer },
  toJSON: () => ({ endpoint: "https://push.test/e", keys: { p256dh: "p", auth: "a" } }),
  unsubscribe: async () => {
    subscribed = false;
    unsubscribed++;
    return true;
  },
};
const registration = {
  pushManager: {
    getSubscription: async () => (subscribed ? subscription : null),
    subscribe: async () => {
      subscribed = true;
      return subscription;
    },
  },
  getNotifications: async () => [],
  update: async () => {
    updated++;
  },
};
Object.defineProperty(globalThis, "navigator", {
  value: {
    serviceWorker: {
      getRegistration: async () => (registered ? registration : undefined),
      register: async () => {
        registerCalls++;
        registered = true;
      },
      get ready() {
        return Promise.resolve(registration);
      },
    },
  },
  configurable: true,
});

/** What the server answers the subscription PUT with, and what was called. */
let putAnswer: () => Response = () => new Response(null, { status: 204 });
const calls: string[] = [];
Object.defineProperty(globalThis, "fetch", {
  value: async (url: string, init: RequestInit = {}) => {
    const path = new URL(url, "http://x").pathname.replace(/^(\/api)?\/v1/, "");
    calls.push(`${init.method ?? "GET"} ${path}`);
    if (path === "/push/web/key") return Response.json({ public_key: serverKeyB64Url });
    if (path === "/push/web/subscription" && init.method === "PUT") return putAnswer();
    return new Response(null, { status: 204 });
  },
  configurable: true,
});

const { accountKey } = await import("../accountStorage");
const push = await import("./push");
const { updateNotificationPrefs } = await import("./prefs");

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

const ME = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const KEPT = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const inUse = () =>
  Response.json({ error: { code: "PUSH_TOKEN_IN_USE", message: "in use" } }, { status: 409 });

function world(opts: { kept: boolean }): void {
  memory.clear();
  memory.set("shroud.session", JSON.stringify({ token: "", user: { id: ME, username: "b" }, device: { id: "d" } }));
  memory.set(accountKey(ME, `shroud.vault.${ME}`), "{}");
  if (opts.kept) {
    memory.set(accountKey(KEPT, `shroud.vault.${KEPT}`), "{}");
    memory.set(accountKey(KEPT, "shroud.kept"), "2026-12-01T00:00:00.000Z");
  }
  subscribed = true;
  unsubscribed = 0;
  calls.length = 0;
  putAnswer = () => new Response(null, { status: 204 });
}

// The kept account holds the subscription: B is refused, and the browser keeps it for A.
world({ kept: true });
putAnswer = inUse;
let outcome = await push.enableNotifications("t");
check(outcome === "in-use", `the outcome says so: ${outcome}`);
check(subscribed && unsubscribed === 0, "the subscription stays: the kept account's wake-up needs it");
check(push.pushInUseElsewhere(), "Settings can tell");
check(calls.includes("PUT /push/web/wake-subscription"), `the endpoint is registered for this account's removal push: ${calls.join()}`);

// A later sync that the server accepts (A's session ended meanwhile) clears it.
putAnswer = () => new Response(null, { status: 204 });
await push.syncNotifications("t");
check(!push.pushInUseElsewhere(), "accepted: no longer in use elsewhere");

// Alone, the same refusal is a stale row of an account no longer here: as before, start afresh.
world({ kept: false });
putAnswer = inUse;
outcome = await push.enableNotifications("t");
check(outcome === "open-only" && !subscribed && !push.pushInUseElsewhere(), `alone: unsubscribed, open only (${outcome})`);
check(!calls.includes("PUT /push/web/wake-subscription"), "alone, no wake-up: the next unlock subscribes afresh");

// Another refusal (a push service the server does not send to) is the endpoint's, for everybody.
world({ kept: true });
putAnswer = () => Response.json({ error: { code: "VALIDATION", message: "no" } }, { status: 400 });
outcome = await push.enableNotifications("t");
check(outcome === "open-only" && !subscribed, `a refused endpoint goes, as before (${outcome})`);

// Turning off with A kept: B's server row goes, the browser's subscription stays.
world({ kept: true });
await push.disableNotifications("t");
check(calls.includes("DELETE /push/web/subscription"), `B's row is deleted: ${calls.join()}`);
check(subscribed && unsubscribed === 0, "the subscription stays for A");

// Alone: both go, as before.
world({ kept: false });
await push.disableNotifications("t");
check(calls.includes("DELETE /push/web/subscription") && !subscribed, "alone: both go");

// A sync that finds notifications off: the same two cases.
world({ kept: true });
updateNotificationPrefs({ enabled: false });
await push.syncNotifications("t");
check(calls.includes("DELETE /push/web/subscription") && subscribed, "sync, A kept: only B's row goes");
world({ kept: false });
updateNotificationPrefs({ enabled: false });
await push.syncNotifications("t");
check(!subscribed, "sync, alone: the subscription goes too");

// Once per load: an existing worker is asked to update; none is ever registered for it.
push.refreshWorker();
await new Promise((resolve) => setTimeout(resolve, 0));
check(updated === 1, "the registered worker updates");
registered = false;
push.refreshWorker();
await new Promise((resolve) => setTimeout(resolve, 0));
check(updated === 1 && registerCalls === 0, "without one, nothing is registered");

console.log("push selftest ok");
