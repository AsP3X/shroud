/** No input for this long locks the chats. */
export const IDLE_MS = 5 * 60 * 1000;
/** A tab hidden for this long locks, when "lock when hidden" is on. */
export const HIDE_LOCK_MS = 15_000;

/** What the auto-lock knows about the time since it last looked. */
export interface LockClock {
  /** `Date.now()` of the last pointer or key input. */
  lastInput: number;
  /** `Date.now()` when the tab was hidden, 0 while it has been visible. */
  hiddenAt: number;
  /** Whether a hidden tab locks at all (the setting, and not while the page unloads). */
  hiddenLocks: boolean;
}

/**
 * Whether a lock deadline has passed at `now`, by the wall clock.
 *
 * The lock's timers stop while the machine sleeps, the browser freezes a background tab, or the
 * page sits in the back/forward cache. Whoever comes back hours later must find the chats locked,
 * so every return to the page asks this before it starts a fresh idle period.
 */
export function lockIsDue(now: number, clock: LockClock): boolean {
  if (now - clock.lastInput >= IDLE_MS) return true;
  return clock.hiddenLocks && clock.hiddenAt > 0 && now - clock.hiddenAt >= HIDE_LOCK_MS;
}
