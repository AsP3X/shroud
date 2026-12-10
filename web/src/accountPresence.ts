import {
  ACCOUNT_PREFIX,
  parseAccountKey,
  parseLegacyName,
  sessionUserId,
  SIGNED_IN_NAME,
  WIPE_PENDING_NAME,
  type ReadStore,
} from "./accountStorage";
import { poolCandidates } from "./storageMigration";

/*
 * Which accounts this browser holds anything of (docs/web-account-storage-plan.md §6.4, step 6).
 * The wipe asks it whether an account is the last one; the push code asks it before touching the
 * one push subscription every account here shares; a removal that names an account nobody here
 * has is dropped.
 */

/** The browser's wipe marker, from before accounts were kept apart. */
const BROWSER_WIPE_MARKER = "shroud.wipe-pending";

/** A wipe marker, the browser's or an account's: it outlives the wipe it marks, and owns nothing. */
export function isPreservedStorageKey(key: string): boolean {
  return (
    key === BROWSER_WIPE_MARKER ||
    (key.startsWith(ACCOUNT_PREFIX) && parseAccountKey(key)?.logicalName === WIPE_PENDING_NAME)
  );
}

function keysOf(store: ReadStore): string[] {
  const keys: string[] = [];
  try {
    for (let i = 0; i < store.length; i++) {
      const key = store.key(i);
      if (key !== null) keys.push(key);
    }
  } catch {
    /* unreadable storage holds nobody */
  }
  return keys;
}

/** Every account with anything here besides a wipe marker: items, a session, a claim on the legacy pool. */
export function accountsHere(store: ReadStore = localStorage): string[] {
  const here = new Set<string>();
  for (const key of keysOf(store)) {
    if (isPreservedStorageKey(key)) continue;
    const owner = parseAccountKey(key)?.userId ?? parseLegacyName(key)?.userId;
    if (owner) here.add(owner);
  }
  try {
    for (const candidate of poolCandidates(store as Storage)) here.add(candidate);
  } catch {
    /* no pool */
  }
  const session = sessionUserId(store);
  if (session) here.add(session);
  return [...here];
}

/**
 * Accounts signed in here but not open (`accountSwitch.ts`): each keeps its token sealed in its
 * own vault while another account, or nobody, is open. They belong to someone signed in, so a
 * load with no session never sweeps them as leftovers.
 */
export function signedInHere(store: ReadStore = localStorage): string[] {
  const found = new Set<string>();
  for (const key of keysOf(store)) {
    if (!key.startsWith(ACCOUNT_PREFIX)) continue;
    const parsed = parseAccountKey(key);
    if (parsed?.userId && parsed.logicalName === SIGNED_IN_NAME) found.add(parsed.userId);
  }
  return [...found];
}

/** The accounts here other than `userId`. */
export function othersHere(userId: string | null, store: ReadStore = localStorage): string[] {
  const me = userId?.toLowerCase() ?? null;
  return accountsHere(store).filter((id) => id !== me);
}

/** Whether `userId` has anything here. */
export function isHere(userId: string, store: ReadStore = localStorage): boolean {
  return accountsHere(store).includes(userId.toLowerCase());
}
