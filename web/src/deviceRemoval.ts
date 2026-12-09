import { sha256 } from "@noble/hashes/sha2.js";
import { accountsHere, isHere } from "./accountPresence";
import { isUserId, readTokenHash as readAccountTokenHash, sessionUserId, tokenHashes } from "./accountStorage";
import { api } from "./api/client";
import { keptAccounts } from "./awaitingPhrase";
import { bytesToB64, utf8 } from "./crypto/bytes";

/*
 * Removing this browser from another device's Devices list wipes it at once — the same full
 * wipe as Log Out (`deviceWipe.ts`), whatever the page is doing:
 *
 * - Unlocked, the shell hears it from the server: a 401 `DEVICE_REMOVED` on its poll, or the
 *   socket's `auth.error` (see AppShell).
 * - Locked (the PIN screen, or the PIN-setup and phrase screens), the token is sealed in the
 *   vault and the page cannot make an authenticated call. It asks `POST /auth/session-status`
 *   instead, with the token's SHA-256 — the one thing it can read while locked.
 * - Any page, and a browser with no Shroud tab open: the server sends a Web Push. The service
 *   worker (`public/sw.js`) tells every open tab, and with none open deletes what it can reach
 *   itself and leaves a marker (a Cache Storage entry, since a worker has no localStorage) that
 *   the next page load acts on before it shows anything.
 *
 * A browser can keep several accounts (docs/web-account-storage-plan.md): one signed in, others
 * kept for their phrase. Each has its own token hash, and the server is asked about each. A
 * removal that names an account erases that account only: the signed-in one through the wipe
 * dialog, a kept one quietly (`wipeAccountQuietly`). The worker's push and marker name the
 * account too; one from an older server or worker that names nobody is checked with the server
 * for every account here before anything is erased (plan step 6, D7).
 */

/**
 * Standard Base64 of SHA-256 over the token's UTF-8 bytes — what `session-status` looks up.
 *
 * It sits in localStorage in the clear because the lock screen must be able to ask whether this
 * browser was removed, and locked it can read nothing sealed. It is safe there: the server hashes
 * every token presented to it, so the hash cannot authenticate, and it says nothing about the
 * account beyond "a session existed".
 */

export function tokenHash(token: string): string {
  return bytesToB64(sha256(utf8(token)));
}

/** The account a legacy hash slot belongs to: the signed-in one, else the most recently kept. */
function defaultAccount(): string | null {
  return sessionUserId() ?? keptAccounts()[0] ?? null;
}

function legacyHash(): string | null {
  try {
    // A legacy slot the migration could not move yet (plan §5.6).
    return localStorage.getItem("shroud.token-hash");
  } catch {
    return null;
  }
}

/** The hash to ask with for the signed-in account, or else the most recently kept account. */
export function readTokenHash(): string | null {
  const userId = defaultAccount();
  return (userId ? readAccountTokenHash(userId) : null) ?? legacyHash();
}

/** At most this many hashes per round: `session-status` allows 60 a minute per address. */
const MAX_HASHES_PER_ROUND = 5;

/**
 * Every account's hash to ask with, the signed-in account's first, then the kept ones, most
 * recently kept first. `skipUserId`: an account unlocked in the shell, which hears of its own
 * removal from the server directly. `userId` null: a legacy slot with no account to name.
 */
export function hashesToAsk(skipUserId?: string | null): { userId: string | null; hash: string }[] {
  const skip = skipUserId?.toLowerCase() ?? null;
  const order = [sessionUserId(), ...keptAccounts()];
  const rank = (userId: string) => (order.includes(userId) ? order.indexOf(userId) : order.length);
  const found: { userId: string | null; hash: string }[] = tokenHashes().sort((a, b) => rank(a.userId) - rank(b.userId));
  const legacy = legacyHash();
  const owner = defaultAccount();
  if (legacy && !found.some((entry) => entry.userId === owner)) found.push({ userId: owner, hash: legacy });
  return found.filter((entry) => entry.userId === null || entry.userId !== skip).slice(0, MAX_HASHES_PER_ROUND);
}

/* --- asking the server while locked -------------------------------------------------------- */

const PROBE_EVERY_MS = 30_000;
/** Showing a tab fires both `visibilitychange` and `focus`; one question is enough. */
const PROBE_GAP_MS = 5_000;

/**
 * What the server says about the session behind `hash`. `removed` is true for a removed device
 * or a deleted account; `reason` is `account_deleted` when the account is gone, otherwise null.
 * Null when it could not say: offline, rate-limited (429), a server error. Only a definite
 * `removed: true` wipes.
 */
export async function askSessionRemoved(
  hash: string,
): Promise<{ removed: boolean; reason: string | null } | null> {
  try {
    const status = await api.sessionStatus(hash);
    if (typeof status?.removed !== "boolean") return null;
    return { removed: status.removed, reason: typeof status.reason === "string" ? status.reason : null };
  } catch {
    return null;
  }
}

/** Only this reason changes a removal wipe into "the account was deleted". */
function accountDeletedReason(reason: string | null | undefined): string | null {
  return reason === "account_deleted" ? "account_deleted" : null;
}

/**
 * Asks about every account this browser keeps (`hashesToAsk`): on start, whenever the tab is
 * shown or focused, and every 30 s while it is visible. A hidden tab does not ask — its timers
 * stall anyway, and the push covers it. Calls `onRemoved` once per removed account, with
 * `account_deleted` when that is why, and the account's id. Returns a disposer.
 */
export function watchForRemoval(
  onRemoved: (reason: string | null, userId: string | null) => void,
  skipUserId?: string | null,
): () => void {
  let stopped = false;
  let inflight = false;
  let lastAsked = 0;
  /** Hashes already reported: each removal is reported once. */
  const reported = new Set<string>();

  async function ask(force: boolean) {
    if (stopped || inflight || document.hidden) return;
    if (!force && Date.now() - lastAsked < PROBE_GAP_MS) return;
    // A session from before its hash existed has none: the next unlock stores it (session.ts).
    const targets = hashesToAsk(skipUserId).filter((target) => !reported.has(target.hash));
    if (targets.length === 0) return;
    inflight = true;
    lastAsked = Date.now();
    try {
      for (const target of targets) {
        const status = await askSessionRemoved(target.hash);
        if (stopped) return;
        // A login meanwhile (this tab or another) replaced the hash: the answer was about the
        // old session, which the new one supersedes anyway.
        const still = hashesToAsk(skipUserId).some((entry) => entry.userId === target.userId && entry.hash === target.hash);
        if (status?.removed === true && still) {
          reported.add(target.hash);
          onRemoved(accountDeletedReason(status.reason), target.userId);
        }
      }
    } finally {
      inflight = false;
    }
  }

  const onShown = () => void ask(false);
  const timer = window.setInterval(() => void ask(true), PROBE_EVERY_MS);
  document.addEventListener("visibilitychange", onShown);
  window.addEventListener("focus", onShown);
  window.addEventListener("online", onShown);
  void ask(true);
  return () => {
    stopped = true;
    window.clearInterval(timer);
    document.removeEventListener("visibilitychange", onShown);
    window.removeEventListener("focus", onShown);
    window.removeEventListener("online", onShown);
  };
}

/* --- who runs the wipe --------------------------------------------------------------------- */

type Owner = "shell" | "app";
/** `userId` null: the signal did not say which account (the worker's push, for now). */
type Handler = (reason: string | null, userId: string | null) => void;
const handlers: Record<Owner, Handler | null> = { shell: null, app: null };
/** Signalled before anything was listening (the worker's marker at startup, an early message). */
let pending = false;
/** `account_deleted` when that signal said so; a later plain removal must not downgrade it. */
let pendingReason: string | null = null;
/** Removals of accounts that are not signed in, waiting for the app: user id → reason. */
const pendingKept = new Map<string, string | null>();

/**
 * This browser was removed from an account. `reason` `account_deleted` means the account was
 * deleted. For the signed-in account, or when the signal names none, the chat shell runs the
 * wipe when it is mounted (it hangs up a call first and owns the dialog); otherwise the app does,
 * over whatever screen is showing. For another account kept here, the app wipes it quietly and
 * the shell is never told; an account with nothing here is ignored.
 */
export function signalDeviceRemoved(reason?: string | null, userId?: string | null): void {
  const next = accountDeletedReason(reason);
  const named = userId?.toLowerCase() ?? null;
  if (named !== null && named !== sessionUserId()) {
    // Nothing of it here (a stale push): with no other account here, a wipe of it would count as
    // the last one and sweep the browser.
    if (!isHere(named)) return;
    if (handlers.app) handlers.app(next, named);
    else if (pendingKept.get(named) !== "account_deleted") pendingKept.set(named, next);
    return;
  }
  const handler = handlers.shell ?? handlers.app;
  if (handler) {
    handler(next, named);
    return;
  }
  if (!(pending && pendingReason === "account_deleted")) pendingReason = next;
  pending = true;
}

/** A removal is waiting for its handler — read by the app's first render. */
export function removalPending(): boolean {
  return pending;
}

/** The waiting signal's reason, or null when nothing is waiting or it was a plain removal. */
export function pendingRemovalReason(): string | null {
  return pending ? pendingReason : null;
}

export function onDeviceRemoved(owner: Owner, handler: Handler): () => void {
  handlers[owner] = handler;
  if (owner === "app" && pendingKept.size > 0) {
    const waiting = [...pendingKept];
    pendingKept.clear();
    queueMicrotask(() => {
      for (const [userId, reason] of waiting) signalDeviceRemoved(reason, userId);
    });
  }
  if (pending) {
    const reason = pendingReason;
    pending = false;
    pendingReason = null;
    // Whoever is registered by then runs it (a remount may have replaced this handler).
    queueMicrotask(() => {
      const current = handlers.shell ?? handlers.app;
      if (current) current(reason, null);
      else {
        pending = true;
        pendingReason = reason;
      }
    });
  }
  return () => {
    if (handlers[owner] === handler) handlers[owner] = null;
  };
}

/* --- the service worker -------------------------------------------------------------------- */

/** Must match `public/sw.js`. */
const WORKER_MESSAGE = "shroud.device-removed";
/**
 * Cache Storage the worker writes to when a removal push arrives: one entry per account it named,
 * `/device-removed/<user id>` with `{ device, reason, at }`, and `/device-removed` for a push that
 * named nobody (an older server or worker): `{ reason: "account_deleted" }`, or a timestamp.
 * A wipe drops its account's entry; the wipe of the last account deletes the cache with the rest.
 */
export const REMOVED_MARKER_CACHE = "shroud.device-removed";
/** Must match the URLs `public/sw.js` puts the markers at. */
const MARKER_URL = "/device-removed";
const NAMED_MARKER_PREFIX = "/device-removed/";
const MARKER_CHECK_TIMEOUT_MS = 1500;

function userIdOf(value: unknown): string | null {
  const id = typeof value === "string" ? value.toLowerCase() : "";
  return isUserId(id) ? id : null;
}

/** Once per page: the worker's removal message starts the wipe from any screen. */
export function installRemovalMessages(): void {
  if (typeof navigator === "undefined" || !("serviceWorker" in navigator)) return;
  const container = navigator.serviceWorker;
  container.addEventListener("message", (event: MessageEvent) => {
    const data = event.data as { type?: unknown; reason?: unknown; user?: unknown } | null;
    if (data?.type !== WORKER_MESSAGE) return;
    const reason = typeof data.reason === "string" ? data.reason : null;
    const user = userIdOf(data.user);
    if (user || accountsHere().length <= 1) {
      signalDeviceRemoved(reason, user);
      return;
    }
    // Named nobody, and several accounts are here: only the server can say which was removed (D7).
    void resolveUnnamedRemoval().then(async (found) => {
      for (const removed of found.removed) signalDeviceRemoved(removed.reason ?? reason, removed.userId);
      if (found.complete) await clearUnnamedMarker();
    });
  });
  container.startMessages();
}

/** What a removal found at load asks for: one signal for the dialog's path, and kept accounts to erase quietly. */
export type LoadRemoval = {
  /** For `signalDeviceRemoved`: the signed-in account, or (one account here) an unnamed removal. */
  signal: { reason: string | null; userId: string | null } | null;
  kept: { userId: string; reason: string | null }[];
};

type Marker = { userId: string | null; reason: string | null };

/**
 * The worker saw a removal while no Shroud tab was open (or before this one could act). Bounded:
 * a Cache Storage that never answers must not keep the app from starting — an answer that comes
 * later still signals the removal.
 *
 * Each marker is checked against the server with its account's hash: a marker left behind by an
 * earlier removal (the push landed after that wipe had finished) must not wipe a newer login.
 * Only a definite "not removed" drops it; offline, a marker that names its account is trusted.
 * The reason is the server's when it answered, and the marker's when it could not.
 */
export async function removedWhileClosed(): Promise<LoadRemoval | null> {
  if (typeof caches === "undefined") return null;
  let settled = false;
  let timer = 0;
  const marked = caches.has(REMOVED_MARKER_CACHE).catch(() => false);
  const found = await Promise.race([
    marked,
    new Promise<boolean>((resolve) => {
      timer = window.setTimeout(() => resolve(false), MARKER_CHECK_TIMEOUT_MS);
    }),
  ]);
  window.clearTimeout(timer);
  settled = true;
  if (!found) {
    void marked.then(async (late) => {
      if (!late || !settled) return;
      const removal = await removalsFromMarkers();
      if (!removal) return;
      if (removal.signal) signalDeviceRemoved(removal.signal.reason, removal.signal.userId);
      for (const kept of removal.kept) signalDeviceRemoved(kept.reason, kept.userId);
    });
    return null;
  }
  return removalsFromMarkers();
}

function markerPath(request: Request | string): string | null {
  try {
    return new URL(typeof request === "string" ? request : request.url, "http://marker").pathname;
  } catch {
    return null;
  }
}

async function markerCache(): Promise<Cache | null> {
  try {
    if (typeof caches.open !== "function") return null;
    return await caches.open(REMOVED_MARKER_CACHE);
  } catch {
    return null;
  }
}

/** Every marker the worker left, oldest layout included. Unreadable: one unnamed marker, so nothing is missed. */
async function readMarkers(): Promise<Marker[]> {
  const cache = await markerCache();
  if (!cache || typeof cache.keys !== "function") return [{ userId: null, reason: await readMarkerReason(cache) }];
  try {
    const markers: Marker[] = [];
    for (const request of await cache.keys()) {
      const path = markerPath(request);
      if (path === MARKER_URL) {
        markers.push({ userId: null, reason: await readMarkerReason(cache) });
      } else if (path?.startsWith(NAMED_MARKER_PREFIX)) {
        const userId = userIdOf(path.slice(NAMED_MARKER_PREFIX.length));
        if (userId) markers.push({ userId, reason: await readMarkerReason(cache, path) });
      }
    }
    return markers;
  } catch {
    return [{ userId: null, reason: null }];
  }
}

/** A marker's reason, or null when it is a plain removal or cannot be read. */
async function readMarkerReason(cache: Cache | null, path = MARKER_URL): Promise<string | null> {
  try {
    const response = await cache?.match(path);
    if (!response) return null;
    const parsed = JSON.parse(await response.text()) as { reason?: unknown };
    return accountDeletedReason(typeof parsed.reason === "string" ? parsed.reason : null);
  } catch {
    return null;
  }
}

/** The hash to ask about one account with, the legacy slot included for the account it stands for. */
function hashFor(userId: string): string | null {
  return readAccountTokenHash(userId) ?? (userId === defaultAccount() ? legacyHash() : null);
}

/** Sorts the markers into what must be erased, and drops those that turn out stale (plan §7.2, step 6). */
async function removalsFromMarkers(): Promise<LoadRemoval | null> {
  const markers = await readMarkers();
  if (markers.length === 0) return null;
  const session = sessionUserId();
  const result: LoadRemoval = { signal: null, kept: [] };
  const erase = (userId: string, reason: string | null) => {
    if (userId === session) result.signal = { reason, userId };
    else if (!result.kept.some((k) => k.userId === userId)) result.kept.push({ userId, reason });
  };
  let asked = 0;
  for (const marker of markers) {
    if (marker.userId === null) {
      if (accountsHere().length <= 1) {
        const removal = await removalIfMarkerApplies(marker.reason);
        asked++;
        if (removal) result.signal = { reason: removal.reason, userId: null };
        continue;
      }
      const found = await resolveUnnamedRemoval();
      asked += MAX_HASHES_PER_ROUND;
      for (const removed of found.removed) erase(removed.userId, removed.reason ?? marker.reason);
      if (found.complete) await clearUnnamedMarker();
      continue;
    }
    const userId = marker.userId;
    if (!isHere(userId)) {
      await clearRemovalMarker(userId);
      continue;
    }
    const hash = hashFor(userId);
    if (!hash) {
      erase(userId, marker.reason);
      continue;
    }
    // Over the server's limit this round: the marker waits for the next load.
    if (asked >= MAX_HASHES_PER_ROUND) continue;
    asked++;
    const status = await askSessionRemoved(hash);
    if (status?.removed === false) await clearRemovalMarker(userId);
    else erase(userId, status?.removed === true ? accountDeletedReason(status.reason) : marker.reason);
  }
  return result.signal || result.kept.length > 0 ? result : null;
}

/**
 * Null when the unnamed marker must not wipe (one account here, as before accounts were kept
 * apart). A definite session-status answer owns the reason: `account_deleted` wipes as the account
 * deleted, and `removed: true` without one stays a plain removal. Offline, the marker's own reason
 * is what the next load uses.
 */
async function removalIfMarkerApplies(markedReason: string | null): Promise<{ reason: string | null } | null> {
  const hash = readTokenHash();
  if (!hash) return { reason: markedReason };
  const status = await askSessionRemoved(hash);
  if (status?.removed === false) {
    await clearUnnamedMarker();
    return null;
  }
  if (status?.removed === true) return { reason: accountDeletedReason(status.reason) };
  return { reason: markedReason };
}

/**
 * A removal that named nobody, with several accounts here: asks the server about each (up to five)
 * and returns those it says were removed. `complete` when every account with a hash answered;
 * until then the unnamed marker stays, and nothing is erased on a guess (D7).
 */
export async function resolveUnnamedRemoval(): Promise<{
  removed: { userId: string; reason: string | null }[];
  complete: boolean;
}> {
  const targets = hashesToAsk();
  const removed: { userId: string; reason: string | null }[] = [];
  let complete = tokenHashes().length + (legacyHash() ? 1 : 0) <= MAX_HASHES_PER_ROUND;
  for (const target of targets) {
    const status = await askSessionRemoved(target.hash);
    if (!status) complete = false;
    else if (status.removed && target.userId) removed.push({ userId: target.userId, reason: accountDeletedReason(status.reason) });
  }
  return { removed, complete };
}

async function dropEntry(path: string): Promise<void> {
  const cache = await markerCache();
  if (!cache) return;
  try {
    await cache.delete(path);
    if (typeof cache.keys === "function" && (await cache.keys()).length === 0) await caches.delete(REMOVED_MARKER_CACHE);
  } catch {
    /* the next load looks again */
  }
}

/** Drops the marker that named nobody, and the cache with it once it is empty. */
export async function clearUnnamedMarker(): Promise<void> {
  if (typeof caches === "undefined") return;
  if (!(await markerCache())?.keys) {
    await clearRemovalMarker();
    return;
  }
  await dropEntry(MARKER_URL);
}

/**
 * With `userId`: that account's marker is done with (its wipe finished, or it was stale). Without:
 * every marker — nothing signed in is left to wipe.
 */
export async function clearRemovalMarker(userId?: string): Promise<void> {
  if (typeof caches === "undefined") return;
  if (userId) {
    await dropEntry(NAMED_MARKER_PREFIX + userId.toLowerCase());
    return;
  }
  try {
    await caches.delete(REMOVED_MARKER_CACHE);
  } catch {
    /* the next load looks again */
  }
}
