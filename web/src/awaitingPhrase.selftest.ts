/*
 * A browser signed out with its sealed chats kept (Forgot PIN, too many wrong PINs, "Use a
 * different account", 14 idle days): the next page load must not sweep them away, and a removal
 * from the account still must.
 */
import { finishWipeOnLoad, hasOrphanedAccountData } from "./deviceWipe";

function check(condition: boolean, message: string): void {
  if (!condition) throw new Error(message);
}

const ME = "6ba7b810-9dad-11d1-80b4-00c04fd430c8";
const DAY_MS = 24 * 60 * 60 * 1000;
const MARKER = "shroud.awaiting-phrase";

function fill(opts: { vault: boolean; idleDays?: number }): void {
  localStorage.clear();
  sessionStorage.clear();
  localStorage.setItem(
    "shroud.session",
    JSON.stringify({ token: "", user: { id: ME, username: "ada" }, device: { id: "d1" } }),
  );
  localStorage.setItem("shroud.token-hash", "hash");
  localStorage.setItem("shroud.last-active", String(Date.now() - (opts.idleDays ?? 0) * DAY_MS));
  localStorage.setItem("shroud.device-anchor", JSON.stringify({ username: "ada", deviceId: "d1" }));
  localStorage.setItem(`shroud.token.${ME}`, "e1.sealed");
  localStorage.setItem(`shroud.identity.${ME}`, opts.vault ? "e1.sealed" : "{}");
  localStorage.setItem("shroud.pt.abc", opts.vault ? "e1.sealed" : "hello");
  if (opts.vault) {
    localStorage.setItem(
      `shroud.vault.${ME}`,
      JSON.stringify({ v: 1, iter: 1, salt: "c2FsdA==", phrase: "cGhyYXNl" }),
    );
  }
}

/* --- 14 idle days, found as the page loads: session.ts checks this while it is imported --- */

fill({ vault: true, idleDays: 15 });
const session = await import("./session");
check(localStorage.getItem("shroud.session") === null, "14 idle days sign the browser out");
check(!hasOrphanedAccountData(localStorage), "and its sealed chats are not leftovers");
check(finishWipeOnLoad() === null, "so the page load does not sweep");
check(localStorage.getItem("shroud.pt.abc") === "e1.sealed", "the messages are still here");
check(session.loadDeviceAnchor("ada") === "d1", "and the next login takes the same device");

/* --- signed out on purpose -------------------------------------------------------------- */

fill({ vault: true });
session.clearSession();
check(localStorage.getItem(`shroud.token.${ME}`) === null, "the sealed token goes");
check(!hasOrphanedAccountData(localStorage), "Forgot PIN keeps the sealed chats across a reload");
check(localStorage.getItem("shroud.token-hash") === "hash", "a removal elsewhere can still be asked about");
// A reload runs the same code again, and the clear may be called twice.
session.clearSession();
check(!hasOrphanedAccountData(localStorage), "a second sign-out does not drop the note");

/* --- signing in again ends the wait ------------------------------------------------------- */

session.saveSession({
  token: "t2",
  user: { id: ME, username: "ada", share_code: "x" },
  device: { id: "d1" },
} as Parameters<typeof session.saveSession>[0]);
check(localStorage.getItem(MARKER) === null, "a new session drops the note");
check(!hasOrphanedAccountData(localStorage), "and the session protects the data from here");

/* --- another account signs in meanwhile and goes back before it has a vault ------------------- */

const OTHER = "3f2504e0-4f89-41d3-9a0c-0305e82c3301";
fill({ vault: true });
session.clearSession();
session.saveSession({
  token: "t3",
  user: { id: OTHER, username: "bob", share_code: "y" },
  device: { id: "d2" },
} as Parameters<typeof session.saveSession>[0]);
session.clearSession();
check(!hasOrphanedAccountData(localStorage), "the first account's sealed chats still wait");
check(
  localStorage.getItem("shroud.token-hash") === null,
  "the second account's hash goes: its removal says nothing about the first account's chats",
);

/* --- what still has to go ------------------------------------------------------------------ */

fill({ vault: false });
session.clearSession();
check(hasOrphanedAccountData(localStorage), "nothing readable is kept: without a vault it is swept as before");
check(localStorage.getItem("shroud.token-hash") === null, "and no hash stays behind");

fill({ vault: true });
session.clearSession();
localStorage.setItem("shroud.wipe-pending", "1");
check(hasOrphanedAccountData(localStorage), "an interrupted wipe outranks the note");

fill({ vault: true });
session.clearSession();
localStorage.removeItem(`shroud.vault.${ME}`);
check(hasOrphanedAccountData(localStorage), "a note without its vault protects nothing");

// Removed from the account elsewhere while waiting for the phrase.
const { forgetAwaitingPhrase, isAwaitingPhrase } = await import("./awaitingPhrase");
fill({ vault: true });
session.clearSession();
check(isAwaitingPhrase(localStorage), "the app knows to keep asking whether it was removed");
forgetAwaitingPhrase();
check(!isAwaitingPhrase(localStorage) && hasOrphanedAccountData(localStorage), "a removal makes it wipeable again");
void finishWipeOnLoad()?.catch(() => undefined);
check(localStorage.getItem("shroud.pt.abc") === null, "and the messages go at once");

console.log("awaiting phrase selftest ok");
process.exit(0);
