import { HIDE_LOCK_MS, IDLE_MS, lockIsDue } from "./autoLockDue";

/*
 * Selftest for the auto-lock's deadline. The lock's timers do not run while the machine sleeps
 * or the browser freezes the tab, so on the way back the wall clock decides, not the timers.
 */

function check(cond: boolean, msg: string): void {
  if (!cond) throw new Error(`autoLockDue selftest: ${msg}`);
}

const t0 = 1_800_000_000_000;
const visible = { lastInput: t0, hiddenAt: 0, hiddenLocks: true };

check(!lockIsDue(t0 + IDLE_MS - 1, visible), "just under the idle limit stays open");
check(lockIsDue(t0 + IDLE_MS, visible), "the idle limit locks");
check(lockIsDue(t0 + 8 * 60 * 60 * 1000, visible), "a laptop asleep for hours locks on return");

const hidden = { lastInput: t0, hiddenAt: t0 + 1000, hiddenLocks: true };
check(!lockIsDue(t0 + 1000 + HIDE_LOCK_MS - 1, hidden), "just under the hidden limit stays open");
check(lockIsDue(t0 + 1000 + HIDE_LOCK_MS, hidden), "a tab hidden past its limit locks");
check(
  !lockIsDue(t0 + 1000 + HIDE_LOCK_MS, { ...hidden, hiddenLocks: false }),
  "a hidden tab stays open when hidden tabs do not lock",
);
check(
  lockIsDue(t0 + IDLE_MS, { ...hidden, hiddenLocks: false }),
  "the idle limit still applies to a hidden tab",
);
// A clock set back never counts as time passed.
check(!lockIsDue(t0 - 60_000, hidden), "a clock set back does not lock");

console.log("autoLockDue selftest: ok");
