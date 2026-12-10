import { accountKey, ACCOUNT_PREFIX, parseAccountKey, SIGNED_IN_NAME, sessionUserId, WIPE_PENDING_NAME } from "./accountStorage";
import type { Session } from "./api/client";
import { awaitPhrase } from "./awaitingPhrase";
import { vaultRemove } from "./crypto/vault";
import { mirrorSignedIn } from "./notifications/workerState";
import { lockNow, PHRASE_PENDING_KEY, SEALED_TOKEN_PREFIX, setLocked, storedSessionMeta, touchLastActive } from "./session";

/*
 * Several accounts signed in on one browser, one of them open (docs/web-account-switching-plan.md
 * §2–§3). `shroud.session` names the open account, as it always did. Each other signed-in account
 * keeps its session facts in its own namespace (`shroud.a.<U>.signed-in`); its token stays sealed
 * in its own vault, and only its own PIN opens that. Switching never removes `shroud.session`: it
 * overwrites it in one write, so other tabs see one change, from one account to the next, and
 * follow it.
 */

/** Signed in on one browser at the same time, the open one included. */
export const MAX_ACCOUNTS = 3;
/** Away this long, a signed-in account asks for its phrase again: today's idle sign-out. */
const STALE_MS = 14 * 24 * 60 * 60 * 1000;
const SESSION_KEY = "shroud.session";
const CHANNEL = "shroud.accounts";

export type SignedInAccount = {
  userId: string;
  username: string;
  session: Session;
  /** Open in this browser now. */
  open: boolean;
  /** When it was last open (ms); now for the open account. */
  at: number;
};

type Stored = { session: Session; at: number };

function keysOf(): string[] {
  const keys: string[] = [];
  try {
    for (let i = 0; i < localStorage.length; i++) {
      const key = localStorage.key(i);
      if (key !== null) keys.push(key);
    }
  } catch {
    /* storage unavailable: nobody */
  }
  return keys;
}

function readStored(userId: string): Stored | null {
  try {
    const raw = localStorage.getItem(accountKey(userId, SIGNED_IN_NAME));
    if (!raw) return null;
    const parsed = JSON.parse(raw) as Stored;
    if (parsed?.session?.user?.id?.toLowerCase() !== userId.toLowerCase()) return null;
    return { session: { ...parsed.session, token: "" }, at: Number(parsed.at) || 0 };
  } catch {
    return null;
  }
}

/** A wipe of this account has begun: it is leaving, not to be opened. */
function leaving(userId: string): boolean {
  try {
    return localStorage.getItem(accountKey(userId, WIPE_PENDING_NAME)) !== null;
  } catch {
    return false;
  }
}

/** Signed-in accounts that are not open, most recently open first. */
function storedAccounts(): (Stored & { userId: string })[] {
  const open = sessionUserId();
  const found: (Stored & { userId: string })[] = [];
  for (const key of keysOf()) {
    if (!key.startsWith(ACCOUNT_PREFIX)) continue;
    const parsed = parseAccountKey(key);
    if (!parsed?.userId || parsed.logicalName !== SIGNED_IN_NAME || parsed.userId === open) continue;
    if (leaving(parsed.userId)) continue;
    const stored = readStored(parsed.userId);
    if (stored) found.push({ ...stored, userId: parsed.userId });
  }
  return found.sort((a, b) => b.at - a.at);
}

/** Every signed-in account: the open one first, then the others, most recently open first. */
export function signedInAccounts(): SignedInAccount[] {
  const list: SignedInAccount[] = [];
  const open = storedSessionMeta();
  if (open) {
    const userId = open.user.id.toLowerCase();
    list.push({ userId, username: open.user.username, session: open, open: true, at: Date.now() });
  }
  for (const s of storedAccounts()) {
    list.push({ userId: s.userId, username: s.session.user.username, session: s.session, open: false, at: s.at });
  }
  return list;
}

/** Room for one more account on this browser (plan N2). */
export function canAddAccount(): boolean {
  return signedInAccounts().length < MAX_ACCOUNTS;
}

/* --- who else wants to know ---------------------------------------------------------------- */

const listeners = new Set<() => void>();
/** Something changed which account is open, or which are signed in: re-read the session. */
export function onAccountsChanged(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}
function changed(): void {
  for (const listener of [...listeners]) listener();
}

/** While something returns a reason (a call), no account is opened: it needs this one's socket. */
let blocker: (() => string | null) | null = null;
export function blockSwitching(reason: () => string | null): () => void {
  blocker = reason;
  return () => {
    if (blocker === reason) blocker = null;
  };
}
/** Why switching is not possible right now, or null. */
export function switchBlockedBy(): string | null {
  return blocker?.() ?? null;
}

/* --- remembering and opening ---------------------------------------------------------------- */

/**
 * The open account stays signed in while another one opens: its session facts go to its own
 * namespace with the time. Its vault closes; its sealed token, token hash and PIN stay as they
 * are. `shroud.session` is left for the caller to overwrite.
 */
export function rememberOpenAccount(): string | null {
  const open = storedSessionMeta();
  if (!open) return null;
  const userId = open.user.id.toLowerCase();
  lockNow();
  try {
    const stored: Stored = { session: { ...open, token: "" }, at: Date.now() };
    localStorage.setItem(accountKey(userId, SIGNED_IN_NAME), JSON.stringify(stored));
  } catch {
    /* quota: the account stays open instead */
    return null;
  }
  return userId;
}

/**
 * A signed-in account away for more than 14 days asks for its phrase again, as the open account
 * does after 14 idle days: it becomes kept, its sealed token goes, its chats stay.
 */
function expire(userId: string): void {
  awaitPhrase(userId);
  vaultRemove(SEALED_TOKEN_PREFIX + userId, userId);
  try {
    localStorage.removeItem(accountKey(userId, SIGNED_IN_NAME));
  } catch {
    /* storage unavailable */
  }
}

export type OpenOutcome =
  /** `shroud.session` names it now, locked: its PIN comes next. */
  | "opened"
  /** Away too long: it waits for its phrase (log in as it). */
  | "expired"
  /** Not signed in here (or leaving). */
  | "unknown"
  /** Something needs the open account (a call). */
  | "busy";

let channel: BroadcastChannel | null | undefined;
function accountsChannel(): BroadcastChannel | null {
  if (channel === undefined) {
    try {
      channel = typeof BroadcastChannel === "undefined" ? null : new BroadcastChannel(CHANNEL);
    } catch {
      channel = null;
    }
  }
  return channel;
}

/**
 * Makes `userId` the open account, locked. The account open until now stays signed in
 * (`rememberOpenAccount`). Every tab follows: this one through `onAccountsChanged`, the others
 * through the `storage` event and the `shroud.accounts` channel (`followAccountSwitches`).
 */
export function openAccount(userId: string, now = Date.now()): OpenOutcome {
  const id = userId.toLowerCase();
  if (switchBlockedBy()) return "busy";
  if (sessionUserId() === id) return "opened";
  const target = readStored(id);
  if (!target || leaving(id)) return "unknown";
  if (now - target.at > STALE_MS) {
    expire(id);
    changed();
    return "expired";
  }
  rememberOpenAccount();
  try {
    localStorage.setItem(SESSION_KEY, JSON.stringify(target.session));
    localStorage.removeItem(accountKey(id, SIGNED_IN_NAME));
  } catch {
    return "unknown";
  }
  setLocked(true);
  touchLastActive(true);
  void mirrorSignedIn();
  accountsChannel()?.postMessage({ type: "switch", user: id });
  changed();
  return "opened";
}

/**
 * Nobody is open (the open account logged out, was removed, or a page from before this was
 * left empty): the most recently open signed-in account becomes open, locked. Not while this tab
 * waits for an account's phrase (Forgot PIN), so a reload does not hide that step. Accounts
 * away too long are expired on the way. Returns the account opened, or null.
 */
export function promoteNextAccount(now = Date.now()): string | null {
  if (storedSessionMeta()) return null;
  try {
    if (sessionStorage.getItem(PHRASE_PENDING_KEY)) return null;
  } catch {
    /* no session storage: nothing is pending */
  }
  for (const next of storedAccounts()) {
    if (now - next.at > STALE_MS) {
      expire(next.userId);
      continue;
    }
    try {
      localStorage.setItem(SESSION_KEY, JSON.stringify(next.session));
      localStorage.removeItem(accountKey(next.userId, SIGNED_IN_NAME));
    } catch {
      return null;
    }
    setLocked(true);
    void mirrorSignedIn();
    changed();
    return next.userId;
  }
  return null;
}

/* --- other tabs ----------------------------------------------------------------------------- */

function userOf(raw: string | null): string | null {
  if (!raw) return null;
  try {
    return (JSON.parse(raw) as Session).user.id.toLowerCase();
  } catch {
    return null;
  }
}

/**
 * Once per page: when another tab replaces the open account with another one, this one locks
 * and reloads onto it, so two tabs never show two accounts. A wipe in another tab has its own
 * channel (`followWipesInOtherTabs`), and a login where nobody was open changes nothing here.
 */
export function followAccountSwitches(onSwitch: () => void = () => window.location.replace("/unlock")): () => void {
  let followed = false;
  const follow = () => {
    if (followed) return;
    followed = true;
    lockNow();
    onSwitch();
  };
  const onStorage = (event: StorageEvent) => {
    if (event.key !== SESSION_KEY) return;
    const before = userOf(event.oldValue), after = userOf(event.newValue);
    if (before && after && before !== after) follow();
  };
  const onMessage = (event: MessageEvent) => {
    if ((event.data as { type?: string } | null)?.type === "switch") follow();
  };
  window.addEventListener("storage", onStorage);
  const ch = accountsChannel();
  ch?.addEventListener("message", onMessage);
  return () => {
    window.removeEventListener("storage", onStorage);
    ch?.removeEventListener("message", onMessage);
  };
}
