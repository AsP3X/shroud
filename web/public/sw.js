/*
 * Shroud's service worker: Web Push notifications, nothing else. It fetches nothing and caches
 * nothing — except the one marker below that says this browser was removed from the account.
 *
 * A push arrives encrypted to this browser (RFC 8291), so only the browser reads it. It holds
 * ids, a kind and — when this browser's settings ask for it — the sender's name; never message
 * text, which the server does not have. The page itself shows richer notifications while it is
 * unlocked (src/notifications/), with the same tags, so one chat never stacks up: its messages
 * share the conversation id, its reactions `<id>:reaction`. Calls share the tag `calls`, so the
 * "Missed call" that follows an unanswered ring replaces it.
 */

const LINES = {
  message: "New message",
  reaction: "Reacted to your message",
  contact_request: "Wants to add you as a contact",
  call: "Incoming call",
  video_call: "Incoming video call",
  missed_call: "Missed call",
  call_ended: "Call ended",
  test: "Notifications are working",
};

/** A ringing call stays up until it is answered to; clicking it only brings Shroud forward. */
const RINGS = ["call", "video_call"];

/*
 * A push for an account that is not the one signed in here — another account kept in this
 * browser for its phrase, or anyone while nobody is signed in — names nothing: no sender, no
 * chat, no badge. Whoever uses the browser learns only that something arrived for some account
 * (docs/web-account-storage-plan.md step 8). The page mirrors who is signed in into this cache
 * (src/notifications/workerState.ts); a push that names no account (an older server) is shown
 * as before.
 */
const OTHER_ACCOUNT = "other_account";
const OTHER_ACCOUNT_LINE = "New activity in another account";
/** Must match src/notifications/workerState.ts. */
const WORKER_STATE_CACHE = "shroud.worker-state";
const SIGNED_IN_URL = "/signed-in";

/*
 * "This browser was removed from your account" (another device's Devices list). One browser can
 * hold several accounts (docs/web-account-storage-plan.md): the push names the account and the
 * device, and only that account is erased. One open tab is told and erases it
 * (src/deviceRemoval.ts, src/deviceWipe.ts). With none open, the worker deletes that account's
 * media database, and its marker makes the next page load finish the job before it shows
 * anything: local storage, which a worker cannot touch, holds the rest. The subscription stays:
 * the other accounts here share it.
 *
 * A push from an older server names nobody. It is handled as before: with no tab open the worker
 * deletes everything it can reach, and the next page load asks the server which account it meant.
 */
const REMOVED = "device_removed";
/** Must match src/deviceRemoval.ts. */
const REMOVED_MESSAGE = "shroud.device-removed";
const REMOVED_MARKER_CACHE = "shroud.device-removed";
/** Must match src/deviceRemoval.ts: the unnamed marker, and the prefix of an account's own. */
const REMOVED_MARKER_URL = "/device-removed";
const REMOVED_MARKER_PREFIX = "/device-removed/";
/** The Whisper weights: public files the page's wipe keeps too. */
const KEPT_CACHES = ["transformers-cache", REMOVED_MARKER_CACHE];
/** src/crypto/mediaCache.ts, for browsers without `indexedDB.databases()`. */
const MEDIA_DB = "shroud-media";
/** src/accountStorage.ts: one media database per account. */
const MEDIA_DB_PREFIX = "shroud-media.";
const USER_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
/** The same words whether or not another account is kept here: the worker cannot tell. */
const REMOVED_NOTICE = "An account was signed out of this browser.";
const DB_DELETE_TIMEOUT_MS = 2500;

/** A notification click that had to open a new window: handed over when that window asks. */
let pendingOpen = null;
const PENDING_OPEN_MS = 2 * 60 * 1000;

self.addEventListener("install", () => {
  self.skipWaiting();
});

self.addEventListener("activate", (event) => {
  event.waitUntil(self.clients.claim());
});

self.addEventListener("push", (event) => {
  const data = payloadOf(event);
  event.waitUntil(data.kind === REMOVED ? deviceRemoved(data) : show(data));
});

/** Only a deleted account adds a reason. Anything else stays today's removal wipe. */
function removalReason(data) {
  return data && data.reason === "account_deleted" ? "account_deleted" : null;
}

/** The account the push names, or null for an older server's push (or one that is not an id). */
function namedUser(data) {
  const user = data && typeof data.user === "string" ? data.user.toLowerCase() : "";
  return USER_ID.test(user) ? user : null;
}

function payloadOf(event) {
  try {
    const data = event.data ? event.data.json() : null;
    if (data && typeof data === "object") return data;
  } catch {
    /* not JSON: still a push, still shown */
  }
  return { kind: "message" };
}

/** The account signed in here, as the page last said; null when nobody is, or it cannot be read. */
async function signedInUser() {
  try {
    const response = await (await caches.open(WORKER_STATE_CACHE)).match(SIGNED_IN_URL);
    return response ? (await response.text()).trim().toLowerCase() : null;
  } catch {
    return null;
  }
}

async function show(data) {
  const user = namedUser(data);
  if (user && user !== (await signedInUser())) return showForOtherAccount(data);
  const kind = typeof data.kind === "string" && LINES[data.kind] ? data.kind : "message";
  await setBadge(data.badge);
  const tag = typeof data.tag === "string" && data.tag ? data.tag : kind;
  // Several messages in one chat read as one notification that counts them.
  let count = 1;
  if (kind === "message") {
    for (const open of await self.registration.getNotifications({ tag })) {
      if (open.data && open.data.kind === "message") count += Number(open.data.count) || 1;
    }
  }
  const title = typeof data.sender === "string" && data.sender ? data.sender : "Shroud";
  const body = kind === "message" && count > 1 ? `${count} new messages` : LINES[kind];
  await self.registration.showNotification(title, {
    body,
    tag,
    renotify: true,
    silent: data.silent === true,
    requireInteraction: RINGS.includes(kind),
    icon: "/icon-192.png",
    timestamp: Date.now(),
    data: {
      kind,
      peer: typeof data.peer_user_id === "string" ? data.peer_user_id : null,
      count,
    },
  });
}

/** One neutral line for every push of accounts not signed in here; it replaces itself. */
async function showForOtherAccount(data) {
  await self.registration.showNotification("Shroud", {
    body: OTHER_ACCOUNT_LINE,
    tag: OTHER_ACCOUNT,
    renotify: true,
    silent: data.silent === true,
    icon: "/icon-192.png",
    timestamp: Date.now(),
    data: { kind: OTHER_ACCOUNT, peer: null, count: 1 },
  });
}

async function deviceRemoved(data) {
  const reason = removalReason(data);
  const user = namedUser(data);
  const device = user && typeof data.device === "string" ? data.device : null;
  // First: a worker stopped halfway still leaves the next page load the whole job.
  await leaveRemovalMarker(reason, user, device);
  const windows = (await self.clients.matchAll({ type: "window", includeUncontrolled: true })).filter(
    (client) => !isAdminConsole(client),
  );
  // One tab runs the wipe; its "wipe" broadcast reloads the others onto the emptied store.
  // Telling every tab would start several wipes that fight over the same databases.
  // The operator console is not one of those tabs. With only that open, the worker wipes
  // what it can, and the marker finishes the job the next time Shroud itself loads.
  const runner =
    windows.find((client) => client.focused) ||
    windows.find((client) => client.visibilityState === "visible") ||
    windows[0];
  if (runner) {
    const message = { type: REMOVED_MESSAGE };
    if (user) {
      message.user = user;
      message.device = device;
    }
    if (reason) message.reason = reason;
    try {
      runner.postMessage(message);
    } catch {
      /* the marker still reaches it on its next load */
    }
  }
  // An open tab runs the wipe itself; deleting its databases under it would only block.
  if (windows.length === 0) {
    // Only the named account's media. Everything else may be another account's, and the
    // subscription is theirs too.
    if (user) await deleteDatabase(MEDIA_DB_PREFIX + user);
    else await Promise.all([deleteDatabases(), deleteCaches(), unsubscribePush()]);
  }
  // Earlier notifications may name a contact. Browsers require one for every push, so a neutral
  // one takes their place.
  try {
    for (const shown of await self.registration.getNotifications()) shown.close();
  } catch {
    /* nothing open */
  }
  await setBadge(0);
  await self.registration.showNotification("Shroud", {
    body: REMOVED_NOTICE,
    tag: REMOVED,
    icon: "/icon-192.png",
    timestamp: Date.now(),
    data: { kind: REMOVED, peer: null, count: 1 },
  });
}

async function leaveRemovalMarker(reason, user, device) {
  try {
    const cache = await caches.open(REMOVED_MARKER_CACHE);
    if (user) {
      // One entry per account, beside any other account's: each is checked and dropped on its own.
      const body = JSON.stringify({ device, reason, at: Date.now() });
      await cache.put(REMOVED_MARKER_PREFIX + user, new Response(body));
      return;
    }
    // A timestamp, as before, unless the account was deleted — then the next load reads the reason.
    const body = reason ? JSON.stringify({ reason }) : String(Date.now());
    await cache.put(REMOVED_MARKER_URL, new Response(body));
  } catch {
    /* no Cache Storage: open tabs still hear the message, and the next unlock gets a 401 */
  }
}

async function deleteDatabases() {
  const names = new Set([MEDIA_DB]);
  try {
    if (typeof indexedDB.databases === "function") {
      for (const db of await indexedDB.databases()) if (db.name) names.add(db.name);
    }
  } catch {
    /* the known one is deleted anyway */
  }
  await Promise.all([...names].map(deleteDatabase));
}

/** Deletes one database; gives up after a while (another tab holding it blocks the delete). */
function deleteDatabase(name) {
  return new Promise((resolve) => {
    const timer = setTimeout(resolve, DB_DELETE_TIMEOUT_MS);
    const done = () => {
      clearTimeout(timer);
      resolve();
    };
    try {
      const request = indexedDB.deleteDatabase(name);
      request.onsuccess = done;
      request.onerror = done;
    } catch {
      done();
    }
  });
}

async function deleteCaches() {
  try {
    const names = await caches.keys();
    await Promise.all(names.filter((name) => !KEPT_CACHES.includes(name)).map((name) => caches.delete(name)));
  } catch {
    /* the page's wipe deletes them */
  }
}

async function unsubscribePush() {
  try {
    const subscription = await self.registration.pushManager.getSubscription();
    await subscription?.unsubscribe();
  } catch {
    /* the server dropped it with the device */
  }
}

async function setBadge(badge) {
  if (typeof badge !== "number" || !("setAppBadge" in self.navigator)) return;
  try {
    if (badge > 0) await self.navigator.setAppBadge(badge);
    else await self.navigator.clearAppBadge();
  } catch {
    /* badges are a nicety */
  }
}

self.addEventListener("notificationclick", (event) => {
  const data = event.notification.data || {};
  event.notification.close();
  // A test notification opens Shroud and nothing in it. So does a ringing call: once unlocked,
  // the socket hands the page the ring if it still rings. So does a removal: the page wipes.
  // So does another account's line: it names no chat, and that account is not signed in.
  const open =
    data.kind === "test" || data.kind === REMOVED || data.kind === OTHER_ACCOUNT || RINGS.includes(data.kind)
      ? null
      : { type: "shroud.open-chat", kind: data.kind || "message", peer: data.peer || null };
  event.waitUntil(openApp(open));
});

function isAppWindow(client) {
  try {
    return new URL(client.url).pathname.startsWith("/app");
  } catch {
    return false;
  }
}

/** The operator console is on this origin at /admin. It is not a Shroud chat window. */
function isAdminConsole(client) {
  try {
    const path = new URL(client.url).pathname;
    return path === "/admin" || path.startsWith("/admin/");
  } catch {
    return false;
  }
}

async function openApp(open) {
  // Most recently focused first: the focused window, else Shroud's chats, else any of its tabs.
  // Skip the operator console, or a notification click would focus that tab instead of a chat.
  const windows = (await self.clients.matchAll({ type: "window", includeUncontrolled: true })).filter(
    (client) => !isAdminConsole(client),
  );
  const client = windows.find((w) => w.focused) || windows.find(isAppWindow) || windows[0];
  if (client) {
    try {
      await client.focus();
    } catch {
      /* focusing is best effort */
    }
    if (open) client.postMessage(open);
    return;
  }
  if (!open) {
    await self.clients.openWindow("/app");
    return;
  }
  // The chat is not in the URL (it would sit in the browser's history); the new window asks.
  pendingOpen = { ...open, at: Date.now() };
  await self.clients.openWindow("/app");
}

self.addEventListener("message", (event) => {
  const data = event.data || {};
  if (data.type !== "shroud.take-pending-open") return;
  const pending = pendingOpen && Date.now() - pendingOpen.at < PENDING_OPEN_MS ? pendingOpen : null;
  pendingOpen = null;
  if (pending && event.source) {
    event.source.postMessage({ type: pending.type, kind: pending.kind, peer: pending.peer });
  }
});

// A rotated subscription needs the session to re-register, which only an unlocked page has:
// the page compares and re-registers each time it opens (src/notifications/push.ts).
