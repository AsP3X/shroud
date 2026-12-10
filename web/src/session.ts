import {
  deviceAnchorFor,
  readTokenHash,
  removeTokenHash,
  writeDeviceAnchor,
  writeSignedInNote,
  writeTokenHash,
  type DeviceAnchor,
} from "./accountStorage";
import type { Session } from "./api/client";
import { HIDE_LOCK_MS, IDLE_MS, lockIsDue } from "./autoLockDue";
import { awaitPhrase, endPhraseWait } from "./awaitingPhrase";
import { forgetPeerKeyCache } from "./crypto/peerIdentity";
import { closeVault, hasVault, isVaultOpen, onVaultOpen, vaultGet, vaultRemove, vaultSet } from "./crypto/vault";
import { tokenHash } from "./deviceRemoval";
import { mirrorSignedIn } from "./notifications/workerState";
import { storageSealed } from "./storageSeal";

const TOKEN_KEY = "shroud.session";
/** The bearer token, sealed in the vault; `shroud.session` keeps only who is signed in. */
export const SEALED_TOKEN_PREFIX = "shroud.token.";
const LOCKED_KEY = "shroud.locked";
const TAB_LIVE_KEY = "shroud.tab-live";
const LAST_ACTIVE_KEY = "shroud.last-active";
const LOCK_HIDDEN_KEY = "shroud.lock-on-hidden";
/**
 * In this tab, an account was just signed out for its phrase (Forgot PIN and the like): until it
 * signs in again, a reload must not open another signed-in account instead
 * (docs/web-account-switching-plan.md §3).
 */
export const PHRASE_PENDING_KEY = "shroud.phrase-pending";
/** Away this long → PIN on the next visit (not a full login). */
const PIN_AFTER_MS = 12 * 60 * 60 * 1000;
/** No activity this long → drop the token; next visit is a full login. The sealed chats stay. */
const LOGOUT_AFTER_MS = 14 * 24 * 60 * 60 * 1000;

/**
 * `shroud.session` says who is signed in on which device; the bearer token itself is sealed in
 * the vault (`shroud.token.<user>`) and only readable unlocked. Between login and the first PIN
 * there is no vault yet, so the token waits in memory; a reload in that window means logging
 * in again.
 * Session metadata lives in localStorage (survives tab close).
 * Closing a tab is not a logout. A reload asks for the PIN: the vault key lived only in that page.
 * Returning after 12h asks for the PIN. 14 days idle clears the session and keeps the sealed chats.
 */
function expireIfStale(): boolean {
  if (!localStorage.getItem(TOKEN_KEY)) return false;
  if (Date.now() - readLastActive() < LOGOUT_AFTER_MS) return false;
  clearSession();
  return true;
}

function gateSessionLock() {
  if (typeof localStorage === "undefined" || typeof sessionStorage === "undefined") return;
  const ephemeral = sessionStorage.getItem(TOKEN_KEY);
  if (ephemeral && !localStorage.getItem(TOKEN_KEY)) {
    localStorage.setItem(TOKEN_KEY, ephemeral);
  }
  sessionStorage.removeItem(TOKEN_KEY);

  if (expireIfStale() || !localStorage.getItem(TOKEN_KEY)) {
    sessionStorage.removeItem(LOCKED_KEY);
    sessionStorage.removeItem(TAB_LIVE_KEY);
    return;
  }

  const idleFor = Date.now() - readLastActive();
  const sameTab = sessionStorage.getItem(TAB_LIVE_KEY) === "1";
  if (idleFor >= PIN_AFTER_MS) {
    sessionStorage.setItem(LOCKED_KEY, "1");
  } else if (!sameTab) {
    sessionStorage.removeItem(LOCKED_KEY);
  }
  // same-tab reload: keep LOCKED if the idle timer already locked this document
  sessionStorage.setItem(TAB_LIVE_KEY, "1");
}

function readLastActive(): number {
  const raw = localStorage.getItem(LAST_ACTIVE_KEY);
  const parsed = raw ? Number(raw) : NaN;
  const now = Date.now();
  if (Number.isFinite(parsed) && parsed <= now + 60_000) return parsed;
  if (storageSealed()) return now;
  try {
    localStorage.setItem(LAST_ACTIVE_KEY, String(now));
  } catch {
    /* quota */
  }
  return now;
}

let lastTouchWrite = 0;

export function touchLastActive(force = false): void {
  if (storageSealed()) return;
  const now = Date.now();
  if (!force && now - lastTouchWrite < 30_000 && lastTouchWrite !== 0) return;
  lastTouchWrite = now;
  try {
    localStorage.setItem(LAST_ACTIVE_KEY, String(now));
  } catch {
    /* quota */
  }
}

gateSessionLock();

export type { DeviceAnchor };

/** The token this page holds in memory: from a login, or read out of the vault. */
let liveToken: { userId: string; token: string } | null = null;

function sealedTokenKey(userId: string): string {
  return SEALED_TOKEN_PREFIX + userId.toLowerCase();
}

/**
 * What `shroud.session` may hold in the clear: who is signed in, on which device id. Nothing
 * that describes the device — its name is sealed on the server and opened only when needed.
 */
function storedMeta(session: Session): Session {
  return { ...session, token: "", device: { id: session.device.id } };
}

function readMeta(): Session | null {
  const raw = localStorage.getItem(TOKEN_KEY);
  if (!raw) return null;
  const meta = JSON.parse(raw) as Session;
  // Builds before sealed device names kept the plaintext name here; drop it on sight.
  if (Object.keys(meta.device ?? {}).some((field) => field !== "id") && !storageSealed()) {
    const scrubbed = { ...meta, device: { id: meta.device.id } };
    localStorage.setItem(TOKEN_KEY, JSON.stringify(scrubbed));
    return scrubbed;
  }
  return meta;
}

/**
 * The signed-in session. Locked, `token` is empty: the app only routes to the unlock screen
 * then. Null when nobody is signed in, or when the token is gone for good (lost before a vault
 * existed, or superseded) — the next step is a login.
 */
export function loadSession(): Session | null {
  try {
    if (expireIfStale()) return null;
    const meta = readMeta();
    if (!meta) return null;
    // Stored before the vault: the unlock seals it (`sealSessionToken`).
    if (meta.token) return meta;
    const userId = meta.user.id.toLowerCase();
    const token =
      (liveToken?.userId === userId ? liveToken.token : null) ?? vaultGet(sealedTokenKey(userId)) ?? "";
    if (token) return { ...meta, token };
    return hasVault(userId) && !isVaultOpen(userId) ? { ...meta, token: "" } : null;
  } catch {
    return null;
  }
}

export function saveSession(session: Session): void {
  if (storageSealed()) return;
  const userId = session.user.id.toLowerCase();
  // Another account open here (Add account) stays signed in, locked, instead of being left
  // behind unreachable: the same as switching away from it (accountSwitch.ts).
  // Only an account with a vault: its PIN opens it again. Without one there is nothing sealed to
  // come back to, and it goes the way it always did.
  let previous: Session | null = null;
  try {
    previous = readMeta();
  } catch {
    /* unreadable: nothing to keep */
  }
  if (previous && previous.user.id.toLowerCase() !== userId && hasVault(previous.user.id.toLowerCase())) {
    lockNow();
    writeSignedInNote(previous);
  }
  liveToken = { userId, token: session.token };
  // A new login supersedes whatever token the vault held; unlocking must not bring it back.
  vaultRemove(sealedTokenKey(userId), userId);
  localStorage.setItem(TOKEN_KEY, JSON.stringify(storedMeta(session)));
  // Only once the session is stored: a tab closed in between must not leave the chats unprotected.
  endPhraseWait(userId);
  // Readable while locked, so the lock screen can ask whether this browser was removed.
  writeTokenHash(userId, tokenHash(session.token));
  sealSessionToken();
  sessionStorage.setItem(TAB_LIVE_KEY, "1");
  touchLastActive(true);
  saveDeviceAnchor(userId, { username: session.user.username, deviceId: session.device.id });
  setLocked(false);
  sessionStorage.removeItem(PHRASE_PENDING_KEY);
  // The worker shows this account's pushes with their sender, and any other account's neutrally.
  void mirrorSignedIn();
}

/**
 * The account's new share code (Settings → Privacy → Reset QR code), kept with the session so
 * the QR code and invite link show it from now on.
 */
export function saveShareCode(shareCode: string): void {
  if (storageSealed()) return;
  try {
    const meta = readMeta();
    if (!meta) return;
    localStorage.setItem(TOKEN_KEY, JSON.stringify({ ...meta, user: { ...meta.user, share_code: shareCode } }));
  } catch {
    /* storage unavailable: the shell reads `/auth/me` again next time it opens */
  }
}

/**
 * Seals the token into the open vault: one held in memory since login, or one a pre-vault
 * browser stored in the clear (which is then stripped from `shroud.session`).
 */
export function sealSessionToken(): void {
  if (storageSealed()) return;
  try {
    const meta = readMeta();
    if (meta?.token) liveToken = { userId: meta.user.id.toLowerCase(), token: meta.token };
    if (!liveToken || !isVaultOpen(liveToken.userId)) return;
    if (!vaultSet(sealedTokenKey(liveToken.userId), liveToken.token)) return;
    if (meta?.token) localStorage.setItem(TOKEN_KEY, JSON.stringify({ ...meta, token: "" }));
  } catch {
    /* storage unavailable: the next unlock tries again */
  }
}

/**
 * Who is signed in, without the token: what the removal wipe names when the session itself can
 * no longer be loaded (the token was only ever in memory, and this page was reloaded).
 */
export function storedSessionMeta(): Session | null {
  try {
    const meta = readMeta();
    return meta ? { ...meta, token: "" } : null;
  } catch {
    return null;
  }
}

/**
 * A session saved before `shroud.token-hash` existed gets one the first time the vault opens —
 * the token is readable then. Until then a locked page cannot ask whether it was removed; the
 * push, and the unlocked shell's 401, still reach it.
 */
function backfillTokenHash(): void {
  if (storageSealed()) return;
  try {
    const session = loadSession();
    if (!session?.token || readTokenHash(session.user.id)) return;
    writeTokenHash(session.user.id, tokenHash(session.token));
  } catch {
    /* storage unavailable: the next unlock tries again */
  }
}

onVaultOpen(backfillTokenHash);

/** Lock: the token leaves memory too, once the vault holds a sealed copy. */
function forgetLiveToken(): void {
  if (liveToken && hasVault(liveToken.userId)) liveToken = null;
}

/**
 * Locks for real: the vault key and the token leave memory, so nothing on disk can be read
 * until the PIN (or the phrase) opens the vault again. Every lock goes through here.
 */
export function lockNow(): void {
  if (storageSealed()) return;
  forgetPeerKeyCache();
  closeVault();
  forgetLiveToken();
  setLocked(true);
}

/**
 * Signs this browser out and keeps its sealed chats, which the phrase opens again after the next
 * login. The note that protects them comes before the session goes, so a page closed in between
 * loses nothing. The token's hash stays with them: it is how a removal on another device is
 * still noticed. Without a vault nothing is sealed, and the next load sweeps as it always did.
 * Log Out does not come through here; it wipes (`deviceWipe.ts`).
 */
export function clearSession(): void {
  const userId = storedSessionMeta()?.user.id;
  const keepsChats = Boolean(userId && hasVault(userId));
  if (userId && keepsChats) awaitPhrase(userId);
  forgetPeerKeyCache();
  closeVault();
  liveToken = null;
  localStorage.removeItem(TOKEN_KEY);
  // The hash stays with kept chats: it is how a removal elsewhere is still noticed.
  if (userId && !keepsChats) removeTokenHash(userId);
  localStorage.removeItem(LAST_ACTIVE_KEY);
  // Only this account's sealed token; another kept account's is its own (plan P11).
  if (userId) vaultRemove(sealedTokenKey(userId), userId);
  sessionStorage.removeItem(TOKEN_KEY);
  sessionStorage.removeItem(LOCKED_KEY);
  sessionStorage.removeItem(TAB_LIVE_KEY);
  if (userId && keepsChats) sessionStorage.setItem(PHRASE_PENDING_KEY, userId.toLowerCase());
  // Nobody is signed in: the kept account's pushes no longer name their sender.
  void mirrorSignedIn();
}

/**
 * The device this browser used for `username` last, whichever account signed in since: each
 * account keeps its own, so a login reuses its device instead of taking a new slot (plan P6).
 */
export function loadDeviceAnchor(username: string): string | null {
  return deviceAnchorFor(username)?.deviceId ?? null;
}

export function saveDeviceAnchor(userId: string, anchor: DeviceAnchor): void {
  if (storageSealed()) return;
  writeDeviceAnchor(userId, anchor);
}

/** iOS calls this "Lock chats in background". Defaults on. */
let lockOnHiddenOverride: boolean | null = null;

export function lockOnHidden(): boolean {
  if (lockOnHiddenOverride !== null) return lockOnHiddenOverride;
  try {
    return localStorage.getItem(LOCK_HIDDEN_KEY) !== "0";
  } catch {
    return true;
  }
}

export function setLockOnHidden(enabled: boolean): void {
  lockOnHiddenOverride = enabled;
  if (storageSealed()) return;
  try {
    localStorage.setItem(LOCK_HIDDEN_KEY, enabled ? "1" : "0");
  } catch {
    /* private mode: the in-memory override still applies for this tab */
  }
}

export function isLocked(): boolean {
  return sessionStorage.getItem(LOCKED_KEY) === "1";
}

export function setLocked(locked: boolean): void {
  if (storageSealed()) return;
  if (locked) sessionStorage.setItem(LOCKED_KEY, "1");
  else sessionStorage.removeItem(LOCKED_KEY);
}

/** Holds that keep the auto-lock off while a call rings or runs (see `holdAutoLock`). */
let autoLockHolds = 0;

/** A call rings or runs in this tab: nothing may lock it or switch the account under it. */
export function callHoldsTab(): boolean {
  return autoLockHolds > 0;
}
const onHoldsReleased = new Set<() => void>();

/**
 * Keeps the idle and hidden-tab locks from firing until the returned release runs: a call must
 * not be cut because nobody touched the keyboard, or because the tab went to the background.
 * When the last hold goes the usual rules apply again, to the time already passed: a tab hidden
 * longer than the limit, or idle longer than it, locks at once. Locking by hand is not held.
 */
export function holdAutoLock(): () => void {
  autoLockHolds += 1;
  let released = false;
  return () => {
    if (released) return;
    released = true;
    autoLockHolds -= 1;
    if (autoLockHolds === 0) for (const recheck of [...onHoldsReleased]) recheck();
  };
}

/** Idle + hidden-tab lock. Returns a disposer. */
export function installAutoLock(onLock: () => void): () => void {
  let timer = window.setTimeout(lock, IDLE_MS);
  let hideTimer = 0;
  let unloading = false;
  let lastInput = Date.now();
  let hiddenAt = document.hidden ? Date.now() : 0;

  function lock() {
    // A wipe already dropped the token and is clearing the tab. Navigating to unlock here
    // would unmount it before it finishes.
    if (storageSealed()) return;
    // A call holds the lock off; `recheck` runs the rules again once it is over.
    if (autoLockHolds > 0) return;
    const wasLocked = isLocked();
    // Idempotent, and first: whatever else happens, the keys leave memory.
    lockNow();
    if (!loadSession()) {
      onLock();
      return;
    }
    if (wasLocked) return;
    onLock();
  }

  /**
   * Locks when a deadline passed while the timers could not run: the machine slept, the browser
   * froze the tab, or the page sat in the back/forward cache. Every return to the page asks this
   * before it starts a fresh idle period. A call's hold still wins (`lock` leaves it alone).
   */
  function lockIfDue(): boolean {
    if (isLocked() || autoLockHolds > 0) return false;
    const hiddenLocks = !unloading && lockOnHidden();
    if (!lockIsDue(Date.now(), { lastInput, hiddenAt, hiddenLocks })) return false;
    lock();
    return true;
  }

  function bump() {
    if (isLocked()) return;
    if (lockIfDue()) return;
    lastInput = Date.now();
    touchLastActive();
    window.clearTimeout(timer);
    window.clearTimeout(hideTimer);
    timer = window.setTimeout(lock, IDLE_MS);
  }

  function onVisibility() {
    if (document.hidden) {
      hiddenAt = Date.now();
      if (unloading || !lockOnHidden()) return;
      window.clearTimeout(hideTimer);
      hideTimer = window.setTimeout(lock, HIDE_LOCK_MS);
    } else {
      if (lockIfDue()) return;
      hiddenAt = 0;
      bump();
    }
  }

  /** The last hold went: whatever came due meanwhile applies now, the rest keeps counting. */
  function recheck() {
    if (isLocked()) return;
    const now = Date.now();
    if (document.hidden && hiddenAt && !unloading && lockOnHidden()) {
      const left = HIDE_LOCK_MS - (now - hiddenAt);
      if (left <= 0) {
        lock();
        return;
      }
      window.clearTimeout(hideTimer);
      hideTimer = window.setTimeout(lock, left);
    }
    const idleLeft = IDLE_MS - (now - lastInput);
    if (idleLeft <= 0) {
      lock();
      return;
    }
    window.clearTimeout(timer);
    timer = window.setTimeout(lock, idleLeft);
  }

  function onPageHide() {
    unloading = true;
    window.clearTimeout(hideTimer);
  }

  function onPageShow() {
    unloading = false;
    if (document.hidden) return;
    if (lockIfDue()) return;
    hiddenAt = 0;
    bump();
  }

  if (document.hidden && lockOnHidden()) {
    hideTimer = window.setTimeout(lock, HIDE_LOCK_MS);
  }

  const events = ["pointerdown", "keydown"] as const;
  for (const ev of events) window.addEventListener(ev, bump);
  document.addEventListener("visibilitychange", onVisibility);
  window.addEventListener("pagehide", onPageHide);
  window.addEventListener("pageshow", onPageShow);
  onHoldsReleased.add(recheck);
  return () => {
    window.clearTimeout(timer);
    window.clearTimeout(hideTimer);
    for (const ev of events) window.removeEventListener(ev, bump);
    document.removeEventListener("visibilitychange", onVisibility);
    window.removeEventListener("pagehide", onPageHide);
    window.removeEventListener("pageshow", onPageShow);
    onHoldsReleased.delete(recheck);
  };
}
