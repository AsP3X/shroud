/**
 * Removing this browser from the account elsewhere: the token hash the lock screen asks with,
 * when an answer wipes, who runs the wipe, and what the service worker does with the push.
 * Run from web/: npx esbuild src/deviceRemoval.selftest.ts --bundle --platform=node --format=esm | node --input-type=module
 */
import { readFileSync } from "node:fs";
import { accountKey } from "./accountStorage";
import {
  clearRemovalMarker,
  hashesToAsk,
  installRemovalMessages,
  onDeviceRemoved,
  pendingRemovalReason,
  REMOVED_MARKER_CACHE,
  removalPending,
  removedWhileClosed,
  resolveUnnamedRemoval,
  signalDeviceRemoved,
  tokenHash,
  watchForRemoval,
} from "./deviceRemoval";

function check(condition: boolean, message: string): void {
  if (!condition) throw new Error(message);
}

const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

/* --- the page's world ---------------------------------------------------------------------- */

const memory = new Map<string, string>();
// Signed in (locked): the hash asked with is this account's own.
const ME = "6ba7b810-9dad-11d1-80b4-00c04fd430c8";
const TOKEN_HASH_KEY = accountKey(ME, "shroud.token-hash");
memory.set("shroud.session", JSON.stringify({ token: "", user: { id: ME, username: "ada" }, device: { id: "d1" } }));
const page = { hidden: false };
const docListeners = new Map<string, Set<() => void>>();
const winListeners = new Map<string, Set<() => void>>();
const intervals = new Map<number, () => void>();
let nextTimer = 1;
const on = (map: Map<string, Set<() => void>>) => (type: string, fn: () => void) => {
  if (!map.has(type)) map.set(type, new Set());
  map.get(type)!.add(fn);
};
const off = (map: Map<string, Set<() => void>>) => (type: string, fn: () => void) => map.get(type)?.delete(fn);
const fire = (map: Map<string, Set<() => void>>, type: string) => {
  for (const fn of [...(map.get(type) ?? [])]) fn();
};

Object.defineProperty(globalThis, "localStorage", {
  value: {
    getItem: (key: string) => memory.get(key) ?? null,
    setItem: (key: string, value: string) => void memory.set(key, value),
    removeItem: (key: string) => void memory.delete(key),
    key: (index: number) => [...memory.keys()][index] ?? null,
    get length() {
      return memory.size;
    },
  },
  configurable: true,
});
Object.defineProperty(globalThis, "document", {
  value: {
    get hidden() {
      return page.hidden;
    },
    addEventListener: on(docListeners),
    removeEventListener: off(docListeners),
  },
  configurable: true,
});
Object.defineProperty(globalThis, "window", {
  value: {
    addEventListener: on(winListeners),
    removeEventListener: off(winListeners),
    setInterval: (fn: () => void) => {
      const id = nextTimer++;
      intervals.set(id, fn);
      return id;
    },
    clearInterval: (id: number) => void intervals.delete(id),
    setTimeout: (fn: () => void, ms: number) => setTimeout(fn, ms),
    clearTimeout: (id: ReturnType<typeof setTimeout>) => clearTimeout(id),
  },
  configurable: true,
});

/** What `session-status` answers next, and what was asked. */
let answer: () => Promise<Response> = async () => Response.json({ removed: false });
const asked: { url: string; body: unknown }[] = [];
Object.defineProperty(globalThis, "fetch", {
  value: async (url: string, init: RequestInit) => {
    asked.push({ url, body: JSON.parse(String(init.body)) });
    return answer();
  },
  configurable: true,
});

/* --- the token hash ------------------------------------------------------------------------ */

// SHA-256("abc"), standard Base64 with padding — the server's `token_hash`.
check(tokenHash("abc") === "ungWv48Bz+pBQUDeXa4iI7ADYaOWF3qctBD/YfIAFa0=", "known SHA-256 vector");
check(tokenHash("ü") !== tokenHash("u"), "hashes the UTF-8 bytes");
check(TOKEN_HASH_KEY === `shroud.a.${ME}.token-hash`, "each account keeps its own hash");

/* --- asking while locked ------------------------------------------------------------------- */

async function watch(run: (removed: () => number) => Promise<void>) {
  let calls = 0;
  const stop = watchForRemoval(() => {
    calls++;
  });
  await flush();
  try {
    await run(() => calls);
  } finally {
    stop();
  }
}

// No hash (a session from before it existed): nothing to ask with.
memory.delete(TOKEN_HASH_KEY);
asked.length = 0;
await watch(async (removed) => {
  check(asked.length === 0 && removed() === 0, "no hash, no request");
});

memory.set(TOKEN_HASH_KEY, tokenHash("token-1"));
asked.length = 0;
await watch(async (removed) => {
  check(asked.length === 1, "asks once on start");
  check(asked[0].url === "/api/v1/auth/session-status", `the endpoint: ${asked[0].url}`);
  check(
    (asked[0].body as { token_hash?: string }).token_hash === tokenHash("token-1"),
    "sends the stored hash",
  );
  check(removed() === 0, "removed: false keeps the browser");

  fire(docListeners, "visibilitychange");
  fire(winListeners, "focus");
  await flush();
  check(asked.length === 1, "showing the tab right after a question does not ask again");

  for (const failure of [
    async () => new Response(JSON.stringify({ error: { code: "RATE_LIMITED" } }), { status: 429 }),
    async () => new Response("", { status: 503 }),
    async () => {
      throw new TypeError("offline");
    },
    async () => Response.json({}),
  ]) {
    answer = failure;
    for (const tick of intervals.values()) tick();
    await flush();
  }
  check(asked.length === 5, `the interval keeps asking: ${asked.length}`);
  check(removed() === 0, "429, 5xx, offline and a malformed answer never wipe");

  page.hidden = true;
  for (const tick of intervals.values()) tick();
  await flush();
  check(asked.length === 5, "a hidden tab does not ask");
  page.hidden = false;

  answer = async () => Response.json({ removed: true });
  for (const tick of intervals.values()) tick();
  await flush();
  check(removed() === 1, "removed: true wipes");
  for (const tick of intervals.values()) tick();
  fire(winListeners, "online");
  await flush();
  check(removed() === 1 && asked.length === 6, "once, and then it stops asking");
});
check(intervals.size === 0, "the disposer clears the interval");
check([...docListeners.values(), ...winListeners.values()].every((set) => set.size === 0), "and the listeners");
answer = async () => Response.json({ removed: false });

/* --- who runs the wipe --------------------------------------------------------------------- */

{
  const log: string[] = [];
  signalDeviceRemoved();
  check(removalPending(), "a removal before anyone listens waits");
  const offApp = onDeviceRemoved("app", () => log.push("app"));
  check(!removalPending(), "the first listener takes it");
  await flush();
  check(log.join() === "app", "and runs it");

  const offShell = onDeviceRemoved("shell", () => log.push("shell"));
  signalDeviceRemoved();
  check(log.join() === "app,shell", "the mounted shell runs it, not the app");
  offShell();
  signalDeviceRemoved();
  check(log.join() === "app,shell,app", "without the shell the app does");
  offApp();
}

{
  let seen: string | null | undefined = "missing";
  const off = onDeviceRemoved("app", (reason) => {
    seen = reason;
  });
  signalDeviceRemoved("account_deleted");
  check(seen === "account_deleted", "a listener hears that the account was deleted");
  signalDeviceRemoved();
  check(seen === null, "a signal without a reason stays a plain removal");
  signalDeviceRemoved("other");
  check(seen === null, "any other reason stays a plain removal");
  off();

  signalDeviceRemoved("account_deleted");
  check(removalPending() && pendingRemovalReason() === "account_deleted", "it waits, and keeps the reason");
  seen = "missing";
  const offLater = onDeviceRemoved("app", (reason) => {
    seen = reason;
  });
  check(!removalPending(), "the listener takes the waiting removal");
  await flush();
  check(seen === "account_deleted", "and then receives the reason");
  offLater();
}

/* --- the service worker -------------------------------------------------------------------- */

type Stored = Map<string, Map<string, string>>;

function fakeCaches(names: string[]): { api: CacheStorage; stored: Stored } {
  const stored: Stored = new Map(names.map((name) => [name, new Map()]));
  const api = {
    async open(name: string) {
      if (!stored.has(name)) stored.set(name, new Map());
      const entries = stored.get(name)!;
      return {
        async put(request: string, response: Response) {
          entries.set(request, await response.text());
        },
        async match(request: string) {
          return entries.has(request) ? new Response(entries.get(request)) : undefined;
        },
      };
    },
    async keys() {
      return [...stored.keys()];
    },
    async has(name: string) {
      return stored.has(name);
    },
    async delete(name: string) {
      return stored.delete(name);
    },
  };
  return { api: api as unknown as CacheStorage, stored };
}

type WorkerRun = {
  posted: unknown[];
  /** Which window (by index) each message went to. */
  postedTo: number[];
  deletedDbs: string[];
  stored: Stored;
  shown: { title: string; body?: string; tag?: string; data?: { kind?: string; peer?: string | null } }[];
  closed: number;
  unsubscribed: boolean;
  /** App badge values set, in order (0 = cleared). */
  badges: number[];
  /** The worker's listeners, to fire a click. */
  listeners: Record<string, (event: unknown) => void>;
};

/** What the worker's browser holds: the legacy media database, two accounts' own, and something else. */
const WORKER_KEPT = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const DATABASES = ["shroud-media", `shroud-media.${WORKER_KEPT}`, `shroud-media.${"6ba7b810-9dad-11d1-80b4-00c04fd430c8"}`, "shroud-other"];
const NOTICE = "An account was signed out of this browser.";

/** `signedIn`: the account the page last told the worker is signed in (step 8). */
async function runWorker(payload: unknown, windows: number, focused = -1, signedIn?: string): Promise<WorkerRun> {
  const listeners: Record<string, (event: unknown) => void> = {};
  const run: WorkerRun = {
    posted: [],
    postedTo: [],
    deletedDbs: [],
    stored: new Map(),
    shown: [],
    closed: 0,
    unsubscribed: false,
    badges: [],
    listeners,
  };
  const { api: cachesApi, stored } = fakeCaches(["transformers-cache", "offline-v1"]);
  if (signedIn) stored.set("shroud.worker-state", new Map([["/signed-in", signedIn]]));
  run.stored = stored;
  const self = {
    addEventListener: (type: string, fn: (event: unknown) => void) => {
      listeners[type] = fn;
    },
    skipWaiting() {},
    navigator: {
      setAppBadge: async (n: number) => void run.badges.push(n),
      clearAppBadge: async () => void run.badges.push(0),
    },
    clients: {
      claim: async () => undefined,
      matchAll: async () =>
        Array.from({ length: windows }, (_, index) => ({
          focused: index === focused,
          visibilityState: index === focused ? "visible" : "hidden",
          postMessage: (m: unknown) => {
            run.posted.push(m);
            run.postedTo.push(index);
          },
        })),
    },
    registration: {
      // One notification from another chat is on screen.
      getNotifications: async (filter?: { tag?: string }) =>
        filter?.tag ? [] : [{ data: { kind: "message" }, close: () => run.closed++ }],
      showNotification: async (title: string, options: NotificationOptions) => {
        run.shown.push({ title, body: options.body, tag: options.tag, data: options.data });
      },
      pushManager: {
        getSubscription: async () => ({
          unsubscribe: async () => {
            run.unsubscribed = true;
            return true;
          },
        }),
      },
    },
  };
  const indexedDB = {
    databases: async () => DATABASES.map((name) => ({ name })),
    deleteDatabase(name: string) {
      const request: { onsuccess?: () => void; onerror?: () => void } = {};
      setTimeout(() => {
        run.deletedDbs.push(name);
        request.onsuccess?.();
      }, 0);
      return request;
    },
  };
  new Function("self", "caches", "indexedDB", readFileSync("public/sw.js", "utf8"))(self, cachesApi, indexedDB);
  let work: Promise<unknown> = Promise.resolve();
  listeners.push({
    data: { json: () => payload },
    waitUntil: (promise: Promise<unknown>) => {
      work = promise;
    },
  });
  await work;
  return run;
}

// A step 1 server names the account and device (cases further down). These first ones are an
// older server's push, which names nobody: handled as before accounts were kept apart.
const REMOVED_PUSH = { v: 1, kind: "device_removed" };

{
  // No tab open: the worker deletes what it can reach and leaves the marker.
  const run = await runWorker(REMOVED_PUSH, 0);
  check(run.posted.length === 0, "nobody to tell");
  check(run.stored.has(REMOVED_MARKER_CACHE), "leaves the marker the page looks for");
  const plainMarker = [...(run.stored.get(REMOVED_MARKER_CACHE)?.values() ?? [])].join("\n");
  check(!plainMarker.includes("account_deleted"), "a push without a reason leaves no deletion reason");
  check(run.stored.has("transformers-cache"), "keeps the Whisper weights");
  check(!run.stored.has("offline-v1"), "deletes every other cache");
  check(
    run.deletedDbs.sort().join() === [...DATABASES].sort().join(),
    `deletes every database: ${run.deletedDbs.join()}`,
  );
  check(run.unsubscribed, "drops its push subscription");
  check(run.closed === 1, "closes notifications that may name a contact");
  check(
    run.shown.length === 1 &&
      run.shown[0].title === "Shroud" &&
      run.shown[0].body === NOTICE,
    `shows one neutral notification: ${JSON.stringify(run.shown)}`,
  );

  // The next page load finds the marker; the wipe's cache step takes it away with the rest.
  Object.defineProperty(globalThis, "caches", {
    value: {
      has: async (name: string) => run.stored.has(name),
      delete: async (name: string) => run.stored.delete(name),
    },
    configurable: true,
  });
  // No hash to ask with: the marker is trusted.
  memory.delete(TOKEN_HASH_KEY);
  check((await removedWhileClosed()) != null, "the page sees the marker");
  // With a hash, the server is asked first: a stale marker must not wipe a newer login.
  memory.set(TOKEN_HASH_KEY, tokenHash("token-2"));
  answer = async () => {
    throw new TypeError("offline");
  };
  check((await removedWhileClosed()) != null, "offline, the marker is trusted");
  answer = async () => Response.json({ removed: true });
  check((await removedWhileClosed()) != null, "the server confirms it");
  answer = async () => Response.json({ removed: false });
  check(!(await removedWhileClosed()), "the server says this session is fine: no wipe");
  check(!run.stored.has(REMOVED_MARKER_CACHE), "and the stale marker is dropped");
  run.stored.set(REMOVED_MARKER_CACHE, new Map());
  await clearRemovalMarker();
  check(!(await removedWhileClosed()), "and it can be cleared");
}

{
  // A Cache Storage slower than the startup check still signals the removal once it answers.
  memory.delete(TOKEN_HASH_KEY);
  let release: (value: boolean) => void = () => undefined;
  Object.defineProperty(globalThis, "caches", {
    value: { has: () => new Promise<boolean>((resolve) => (release = resolve)), delete: async () => true },
    configurable: true,
  });
  const realTimeout = (globalThis as { window: { setTimeout: unknown } }).window.setTimeout;
  (globalThis as { window: { setTimeout: unknown } }).window.setTimeout = (fn: () => void) => setTimeout(fn, 0);
  let wiped = 0;
  const offApp = onDeviceRemoved("app", () => wiped++);
  check(!(await removedWhileClosed()), "the startup check gives up on time");
  release(true);
  await flush();
  await flush();
  check(wiped === 1, "a late answer still starts the wipe");
  offApp();
  (globalThis as { window: { setTimeout: unknown } }).window.setTimeout = realTimeout;
}

{
  // The probe's answer belongs to the hash it asked with: a login meanwhile keeps its session.
  memory.set(TOKEN_HASH_KEY, tokenHash("old-token"));
  let respond: (response: Response) => void = () => undefined;
  answer = () => new Promise<Response>((resolve) => (respond = resolve));
  let calls = 0;
  const stop = watchForRemoval(() => calls++);
  await flush();
  memory.set(TOKEN_HASH_KEY, tokenHash("new-token"));
  respond(Response.json({ removed: true }));
  await flush();
  await flush();
  check(calls === 0, "an answer about the replaced session does not wipe the new one");
  stop();
  answer = async () => Response.json({ removed: false });
}

{
  // A tab is open: it runs the wipe itself, told by the worker.
  const run = await runWorker(REMOVED_PUSH, 3, 2);
  check(run.posted.length === 1 && run.postedTo[0] === 2, "tells one tab, the focused one; the others follow its wipe");
  check(run.deletedDbs.length === 0 && run.stored.has("offline-v1"), "leaves the deleting to the tab");
  check(!run.unsubscribed, "the tab's wipe drops the subscription");
  check(run.stored.has(REMOVED_MARKER_CACHE), "the marker still covers a tab closed before it acts");
  check(run.shown.length === 1 && run.shown[0].body === NOTICE, "still shows the notice");

  // The page end of that message.
  const container: { listener?: (event: { data: unknown }) => void } = {};
  Object.defineProperty(globalThis, "navigator", {
    value: {
      serviceWorker: {
        addEventListener: (_: string, fn: (event: { data: unknown }) => void) => {
          container.listener = fn;
        },
        startMessages() {},
      },
    },
    configurable: true,
  });
  installRemovalMessages();
  let wiped = 0;
  let seen: string | null = "unset";
  const offApp = onDeviceRemoved("app", (reason) => {
    wiped++;
    seen = reason;
  });
  container.listener?.({ data: { type: "shroud.open-chat" } });
  check(wiped === 0, "other worker messages are not a removal");
  container.listener?.({ data: run.posted[0] });
  check(wiped === 1 && seen === null, "a push without a reason starts a plain removal");
  container.listener?.({ data: { type: "shroud.device-removed", reason: "account_deleted" } });
  check(wiped === 2 && seen === "account_deleted", "a push that names account_deleted says so");
  container.listener?.({ data: { type: "shroud.device-removed", reason: "nope" } });
  check(wiped === 3 && seen === null, "any other push reason stays a plain removal");
  offApp();
}

{
  // Every other push is a notification as before, and never touches data.
  const run = await runWorker({ kind: "message", peer_user_id: "x", tag: "c1" }, 0);
  check(run.shown.length === 1 && run.shown[0].body === "New message", "a message push still notifies");
  check(!run.stored.has(REMOVED_MARKER_CACHE) && run.deletedDbs.length === 0, "and deletes nothing");
}

{
  // A deleted account: the worker still deletes the same things, and writes the reason down.
  const run = await runWorker({ v: 1, kind: "device_removed", reason: "account_deleted" }, 0);
  const markerBody = [...(run.stored.get(REMOVED_MARKER_CACHE)?.values() ?? [])].join("\n");
  check(markerBody.includes("account_deleted"), `the marker carries the reason: ${markerBody}`);
  check(
    run.deletedDbs.sort().join() === [...DATABASES].sort().join(),
    `still deletes every database: ${run.deletedDbs.join()}`,
  );
  check(run.stored.has("transformers-cache") && !run.stored.has("offline-v1"), "still keeps only the Whisper weights");
  check(run.unsubscribed, "still drops the push subscription");
  check(run.shown.length === 1 && run.shown[0].body === NOTICE, "the notice is unchanged");
}
{
  const run = await runWorker({ v: 1, kind: "device_removed", reason: "account_deleted" }, 2, 0);
  check(
    JSON.stringify(run.posted[0]) === JSON.stringify({ type: "shroud.device-removed", reason: "account_deleted" }),
    `the open tab is told why: ${JSON.stringify(run.posted[0])}`,
  );
  check(run.deletedDbs.length === 0 && run.stored.has("offline-v1"), "an open tab still does the deleting");
}
{
  const run = await runWorker({ v: 1, kind: "device_removed", reason: "other" }, 1, 0);
  check(
    JSON.stringify(run.posted[0]) === JSON.stringify({ type: "shroud.device-removed" }),
    `an unknown reason is not forwarded: ${JSON.stringify(run.posted[0])}`,
  );
}

{
  // Locked: session-status carries the reason. A removed answer without one stays plain.
  memory.set(TOKEN_HASH_KEY, tokenHash("token-deleted"));
  answer = async () => Response.json({ removed: true, reason: "account_deleted" });
  let reason: string | null | undefined = "missing";
  const stopDeleted = watchForRemoval((next) => {
    reason = next;
  });
  await flush();
  check(reason === "account_deleted", "session-status account_deleted wipes as the account deleted");
  stopDeleted();

  answer = async () => Response.json({ removed: true });
  reason = "missing";
  const stopPlain = watchForRemoval((next) => {
    reason = next;
  });
  await flush();
  check(reason === null, "session-status removed without a reason stays a plain removal");
  stopPlain();
  answer = async () => Response.json({ removed: false });
}

{
  // Closed: the next load reads the reason out of the marker. The server wins when it answers.
  memory.delete(TOKEN_HASH_KEY);
  const entries = new Map<string, string>([["/device-removed", JSON.stringify({ reason: "account_deleted" })]]);
  Object.defineProperty(globalThis, "caches", {
    value: {
      has: async (name: string) => name === REMOVED_MARKER_CACHE && entries.size > 0,
      delete: async () => {
        entries.clear();
        return true;
      },
      open: async () => ({
        match: async (url: string) => {
          const text = entries.get(url);
          return text == null ? undefined : new Response(text);
        },
      }),
    },
    configurable: true,
  });
  const fromMarker = await removedWhileClosed();
  check(fromMarker?.signal?.reason === "account_deleted", "a closed tab reads account_deleted from the marker");

  memory.set(TOKEN_HASH_KEY, tokenHash("token-closed"));
  entries.set("/device-removed", String(Date.now()));
  answer = async () => Response.json({ removed: true, reason: "account_deleted" });
  const fromStatus = await removedWhileClosed();
  check(fromStatus?.signal?.reason === "account_deleted", "session-status names the deletion when the marker does not");

  entries.set("/device-removed", JSON.stringify({ reason: "account_deleted" }));
  answer = async () => Response.json({ removed: true });
  const plain = await removedWhileClosed();
  check(plain?.signal?.reason === null, "session-status without a reason stays a plain removal");

  answer = async () => {
    throw new TypeError("offline");
  };
  const offline = await removedWhileClosed();
  check(offline?.signal?.reason === "account_deleted", "offline, the marker's reason is trusted");
}

/* --- several accounts in one browser (plan step 5, §7.3, §10.7) ------------------------------ */

{
  // ME is signed in; KEPT signed out earlier and waits for its phrase; both have their hash.
  const KEPT = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const keptHash = tokenHash("token-kept");
  const myHash = tokenHash("token-me");
  memory.set(TOKEN_HASH_KEY, myHash);
  memory.set(accountKey(KEPT, "shroud.token-hash"), keptHash);
  memory.set(accountKey(KEPT, `shroud.vault.${KEPT}`), "{}");
  memory.set(accountKey(KEPT, "shroud.kept"), "2026-12-01T00:00:00.000Z");

  check(hashesToAsk().map((h) => h.userId).join() === `${ME},${KEPT}`, "every account's hash, the signed-in one first");
  check(hashesToAsk(ME).map((h) => h.userId).join() === KEPT, "the shell's own account is left to the shell");

  // The server says the kept account was removed; the signed-in one was not.
  answer = async () => Response.json({ removed: (asked.at(-1)?.body as { token_hash?: string }).token_hash === keptHash });
  asked.length = 0;
  const heard: [string | null, string | null][] = [];
  const stop = watchForRemoval((reason, userId) => heard.push([reason, userId]));
  await flush();
  await flush();
  check(asked.length === 2, `asks about both: ${asked.length}`);
  check(heard.length === 1 && heard[0][1] === KEPT, `only the kept account is reported: ${JSON.stringify(heard)}`);
  for (const tick of intervals.values()) tick();
  await flush();
  await flush();
  check(heard.length === 1 && asked.length === 3, "it is reported once; the signed-in one is still asked about");
  stop();

  // Who runs it: the kept account's removal goes to the app, never to the shell's dialog.
  const log: string[] = [];
  const offShell = onDeviceRemoved("shell", (_, userId) => log.push(`shell:${userId}`));
  const offApp = onDeviceRemoved("app", (_, userId) => log.push(`app:${userId}`));
  signalDeviceRemoved(null, KEPT);
  signalDeviceRemoved(null, ME);
  signalDeviceRemoved(null);
  check(log.join() === `app:${KEPT},shell:${ME},shell:null`, `routed by account: ${log.join()}`);
  offShell();
  offApp();

  // Before the app listens, a kept account's removal waits for it, and does not hold the dialog.
  signalDeviceRemoved("account_deleted", KEPT);
  check(!removalPending(), "it is not the signed-in account's removal");
  const later: string[] = [];
  const offLater = onDeviceRemoved("app", (reason, userId) => later.push(`${reason}:${userId}`));
  await flush();
  check(later.join() === `account_deleted:${KEPT}`, `delivered when the app listens: ${later.join()}`);
  offLater();

  // No more than five questions a round.
  for (let i = 0; i < 7; i++) {
    const id = `bbbbbbb${i}-bbbb-4bbb-8bbb-bbbbbbbbbbbb`;
    memory.set(accountKey(id, "shroud.token-hash"), tokenHash(`t${i}`));
  }
  check(hashesToAsk().length === 5, "at most five hashes per round");
  answer = async () => Response.json({ removed: false });
}

/* --- the push names its account (plan step 6, §7.2) ---------------------------------------- */

{
  // No tab open: only the named account's media database goes; its own marker entry says why.
  const named = { v: 1, kind: "device_removed", user: WORKER_KEPT.toUpperCase(), device: "dev-1" };
  const run = await runWorker(named, 0);
  check(run.deletedDbs.join() === `shroud-media.${WORKER_KEPT}`, `only that account's media: ${run.deletedDbs.join()}`);
  check(run.stored.has("offline-v1") && run.stored.has("transformers-cache"), "no cache is deleted");
  check(!run.unsubscribed, "the subscription stays: the other accounts here share it");
  const entries = run.stored.get(REMOVED_MARKER_CACHE)!;
  check([...entries.keys()].join() === `/device-removed/${WORKER_KEPT}`, `one entry, for that account: ${[...entries.keys()].join()}`);
  const body = JSON.parse(entries.get(`/device-removed/${WORKER_KEPT}`)!) as { device: string; reason: null; at: number };
  check(body.device === "dev-1" && body.reason === null && typeof body.at === "number", `the entry: ${JSON.stringify(body)}`);
  check(run.closed === 1, "notifications on screen still close: the worker cannot tell whose they are");
  check(run.shown.length === 1 && run.shown[0].body === NOTICE, `the notice: ${JSON.stringify(run.shown)}`);
}
{
  // A tab is open: it is told which account, and the worker deletes nothing.
  const run = await runWorker({ v: 1, kind: "device_removed", user: WORKER_KEPT, device: "dev-1", reason: "account_deleted" }, 2, 1);
  check(
    JSON.stringify(run.posted[0]) ===
      JSON.stringify({ type: "shroud.device-removed", user: WORKER_KEPT, device: "dev-1", reason: "account_deleted" }),
    `the message names the account: ${JSON.stringify(run.posted[0])}`,
  );
  check(run.deletedDbs.length === 0 && !run.unsubscribed, "the tab does the erasing");
  const body = run.stored.get(REMOVED_MARKER_CACHE)?.get(`/device-removed/${WORKER_KEPT}`) ?? "";
  check(body.includes("account_deleted"), `the entry carries the reason: ${body}`);
}
{
  // A user that is not an id is an older server's push.
  const run = await runWorker({ v: 1, kind: "device_removed", user: "../../etc" }, 0);
  check(run.deletedDbs.length === DATABASES.length && run.unsubscribed, "handled as a push that names nobody");
  check([...(run.stored.get(REMOVED_MARKER_CACHE)?.keys() ?? [])].join() === "/device-removed", "with the unnamed marker");
}

{
  // Step 8 (D6): a push for an account that is not the one signed in here names nothing.
  const ME_ID = "6ba7b810-9dad-11d1-80b4-00c04fd430c8";
  const message = (user?: string) => ({
    v: 1,
    kind: "message",
    ...(user ? { user } : {}),
    tag: "c1",
    peer_user_id: "p1",
    sender: "carol",
    badge: 4,
  });

  let run = await runWorker(message(ME_ID), 0, -1, ME_ID);
  check(
    run.shown.length === 1 && run.shown[0].title === "carol" && run.shown[0].data?.peer === "p1",
    `the signed-in account's push names its sender: ${JSON.stringify(run.shown)}`,
  );
  check(run.badges.join() === "4", `and sets the badge: ${run.badges.join()}`);

  run = await runWorker(message(ME_ID.toUpperCase()), 0, -1, ME_ID);
  check(run.shown[0]?.title === "carol", "the account id is compared without case");

  run = await runWorker(message(WORKER_KEPT), 0, -1, ME_ID);
  const neutral = run.shown[0];
  check(
    run.shown.length === 1 &&
      neutral.title === "Shroud" &&
      neutral.body === "New activity in another account" &&
      neutral.tag === "other_account" &&
      neutral.data?.peer === null &&
      neutral.data?.kind === "other_account",
    `a kept account's push is one neutral line: ${JSON.stringify(run.shown)}`,
  );
  check(!JSON.stringify(run.shown).includes("carol") && !JSON.stringify(run.shown).includes("c1"), "no sender, no chat");
  check(run.badges.length === 0, "the badge is the signed-in account's: untouched");

  run = await runWorker(message(ME_ID), 0);
  check(run.shown[0]?.body === "New activity in another account", "nobody signed in: neutral too");

  run = await runWorker({ v: 1, kind: "call", user: WORKER_KEPT, tag: "calls", sender: "carol" }, 0, -1, ME_ID);
  check(run.shown[0]?.body === "New activity in another account", "a kept account's call rings as the neutral line");

  run = await runWorker(message(), 0, -1, ME_ID);
  check(run.shown[0]?.title === "carol", "a push that names no account (an older server) shows as before");

  // A click on the neutral line opens Shroud and asks for no chat.
  run = await runWorker(message(WORKER_KEPT), 1, 0, ME_ID);
  let work: Promise<unknown> = Promise.resolve();
  run.listeners.notificationclick({
    notification: { data: run.shown[0].data, close() {} },
    waitUntil: (promise: Promise<unknown>) => {
      work = promise;
    },
  });
  await work;
  check(!run.posted.some((m) => (m as { type?: string }).type === "shroud.open-chat"), `no chat is opened: ${JSON.stringify(run.posted)}`);
}

/** A marker cache the page reads entry by entry, as Cache Storage does. */
const markers = new Map<string, string>();
Object.defineProperty(globalThis, "caches", {
  value: {
    has: async (name: string) => name === REMOVED_MARKER_CACHE && markers.size > 0,
    delete: async (name: string) => {
      if (name !== REMOVED_MARKER_CACHE) return false;
      markers.clear();
      return true;
    },
    open: async () => ({
      keys: async () => [...markers.keys()].map((path) => ({ url: `https://shroud.test${path}` })),
      match: async (path: string) => (markers.has(path) ? new Response(markers.get(path)) : undefined),
      delete: async (path: string) => markers.delete(path),
    }),
  },
  configurable: true,
});

{
  // ME is signed in (locked); KEPT waits for its phrase. Each has its own hash.
  const KEPT = WORKER_KEPT;
  const GONE = "cccccccc-cccc-4ccc-8ccc-cccccccccccc";
  const myHash = tokenHash("s6-me");
  const keptHash = tokenHash("s6-kept");
  const reset = () => {
    for (const key of [...memory.keys()]) if (key !== "shroud.session") memory.delete(key);
    memory.set(TOKEN_HASH_KEY, myHash);
    memory.set(accountKey(KEPT, "shroud.token-hash"), keptHash);
    memory.set(accountKey(KEPT, `shroud.vault.${KEPT}`), "{}");
    memory.set(accountKey(KEPT, "shroud.kept"), "2026-12-01T00:00:00.000Z");
    markers.clear();
    asked.length = 0;
  };
  /** The server's view: which hashes are removed, and whether it answers at all. */
  let removedHashes = new Set<string>();
  let deletedAccount = false;
  let offline = false;
  answer = async () => {
    if (offline) throw new TypeError("offline");
    const hash = (asked.at(-1)?.body as { token_hash?: string }).token_hash ?? "";
    const removed = removedHashes.has(hash);
    return Response.json(removed && deletedAccount ? { removed, reason: "account_deleted" } : { removed });
  };
  const named = (userId: string, body: object = { device: "d", reason: null, at: 1 }) =>
    markers.set(`/device-removed/${userId}`, JSON.stringify(body));

  // Removed: a kept account is erased quietly, before the first render.
  reset();
  removedHashes = new Set([keptHash]);
  named(KEPT);
  let found = await removedWhileClosed();
  check(found?.signal === null && JSON.stringify(found?.kept) === JSON.stringify([{ userId: KEPT, reason: null }]), `kept, removed: ${JSON.stringify(found)}`);
  check(asked.length === 1, "asked with that account's hash only");
  check(markers.has(`/device-removed/${KEPT}`), "the entry stays until its wipe is done");

  // Removed because the account was deleted: the server's reason.
  reset();
  deletedAccount = true;
  named(KEPT);
  found = await removedWhileClosed();
  check(found?.kept[0]?.reason === "account_deleted", `the server's reason: ${JSON.stringify(found)}`);
  deletedAccount = false;

  // Not removed (a newer login, or another device): the entry is stale and goes.
  reset();
  removedHashes = new Set();
  named(KEPT);
  found = await removedWhileClosed();
  check(found === null && !markers.has(`/device-removed/${KEPT}`), "a stale entry is dropped, nothing is erased");

  // Offline: the entry is trusted, with its own reason.
  reset();
  offline = true;
  named(KEPT, { device: "d", reason: "account_deleted", at: 1 });
  found = await removedWhileClosed();
  check(found?.kept[0]?.userId === KEPT && found.kept[0].reason === "account_deleted", `offline, trusted: ${JSON.stringify(found)}`);
  offline = false;

  // No hash to ask with (a session from before hashes): the entry is trusted.
  reset();
  memory.delete(accountKey(KEPT, "shroud.token-hash"));
  named(KEPT);
  found = await removedWhileClosed();
  check(found?.kept[0]?.userId === KEPT && asked.length === 0, "no hash: trusted without asking");

  // An account with nothing here: the entry goes, nobody is asked, nothing is erased.
  reset();
  named(GONE);
  found = await removedWhileClosed();
  check(found === null && markers.size === 0 && asked.length === 0, "an account that is not here is dropped");

  // The signed-in account: the dialog's path, named.
  reset();
  removedHashes = new Set([myHash]);
  named(ME);
  found = await removedWhileClosed();
  check(found?.signal?.userId === ME && found.kept.length === 0, `the signed-in account goes to the dialog: ${JSON.stringify(found)}`);

  // Both at once.
  reset();
  removedHashes = new Set([myHash, keptHash]);
  named(ME);
  named(KEPT);
  found = await removedWhileClosed();
  check(found?.signal?.userId === ME && found.kept.map((k) => k.userId).join() === KEPT, `both: ${JSON.stringify(found)}`);

  // An older worker's marker names nobody. Two accounts here: the server says which (D7).
  reset();
  removedHashes = new Set([keptHash]);
  markers.set("/device-removed", String(Date.now()));
  found = await removedWhileClosed();
  check(found?.signal === null && found.kept.map((k) => k.userId).join() === KEPT, `unnamed: only the removed one: ${JSON.stringify(found)}`);
  check(asked.length === 2 && !markers.has("/device-removed"), "both were asked, so the marker goes");

  // ... and offline nothing is erased on a guess; the marker waits.
  reset();
  offline = true;
  markers.set("/device-removed", String(Date.now()));
  found = await removedWhileClosed();
  check(found === null && markers.has("/device-removed"), "unnamed and offline: nothing erased, the marker stays");
  offline = false;

  // A named and an unnamed marker together.
  reset();
  removedHashes = new Set([keptHash]);
  markers.set("/device-removed", String(Date.now()));
  named(KEPT);
  found = await removedWhileClosed();
  check(found?.kept.length === 1 && found.kept[0].userId === KEPT && found.signal === null, `named and unnamed: ${JSON.stringify(found)}`);

  // No more than five questions a load, whatever the entries.
  reset();
  removedHashes = new Set();
  for (let i = 0; i < 7; i++) {
    const id = `ddddddd${i}-dddd-4ddd-8ddd-dddddddddddd`;
    memory.set(accountKey(id, "shroud.token-hash"), tokenHash(`d${i}`));
    named(id);
  }
  await removedWhileClosed();
  check(asked.length === 5, `five questions at most: ${asked.length}`);
  check(markers.size === 2, `the two not asked about wait for the next load: ${markers.size}`);

  // Live: the worker's message names the account, and only the app hears of a kept one.
  reset();
  const container: { listener?: (event: { data: unknown }) => void } = {};
  Object.defineProperty(globalThis, "navigator", {
    value: {
      serviceWorker: {
        addEventListener: (_: string, fn: (event: { data: unknown }) => void) => {
          container.listener = fn;
        },
        startMessages() {},
      },
    },
    configurable: true,
  });
  installRemovalMessages();
  const log: string[] = [];
  const offShell = onDeviceRemoved("shell", (reason, userId) => log.push(`shell:${userId}:${reason}`));
  const offApp = onDeviceRemoved("app", (reason, userId) => log.push(`app:${userId}:${reason}`));
  container.listener?.({ data: { type: "shroud.device-removed", user: KEPT.toUpperCase(), device: "d" } });
  check(log.join() === `app:${KEPT}:null`, `a named kept account goes to the app: ${log.join()}`);
  log.length = 0;
  container.listener?.({ data: { type: "shroud.device-removed", user: GONE } });
  check(log.length === 0, "an account with nothing here is ignored");

  // Live, unnamed, two accounts: asked, and only the removed one is erased.
  removedHashes = new Set([keptHash]);
  markers.set("/device-removed", String(Date.now()));
  asked.length = 0;
  container.listener?.({ data: { type: "shroud.device-removed" } });
  for (let i = 0; i < 4; i++) await flush();
  check(log.join() === `app:${KEPT}:null`, `unnamed: only the removed account: ${log.join()}`);
  check(asked.length === 2 && !markers.has("/device-removed"), "both asked; the marker goes");
  log.length = 0;
  offline = true;
  markers.set("/device-removed", String(Date.now()));
  container.listener?.({ data: { type: "shroud.device-removed" } });
  for (let i = 0; i < 4; i++) await flush();
  check(log.length === 0 && markers.has("/device-removed"), "unnamed and offline: nothing erased, the marker stays");
  offline = false;
  const direct = await resolveUnnamedRemoval();
  check(direct.complete && direct.removed.map((r) => r.userId).join() === KEPT, `resolveUnnamedRemoval: ${JSON.stringify(direct)}`);
  offShell();
  offApp();

  // Clearing one account's entry keeps the others'.
  markers.clear();
  named(KEPT);
  named(ME);
  await clearRemovalMarker(KEPT);
  check([...markers.keys()].join() === `/device-removed/${ME}`, "one account's entry goes, the other stays");
  answer = async () => Response.json({ removed: false });
}

console.log("device removal selftest ok");
