// First of all, before any module reads storage while it loads (session.ts does): move a browser
// from the legacy layout to per-account names (docs/web-account-storage-plan.md §5).
import "./storageBoot";
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { BrowserRouter } from "react-router-dom";
import "@fontsource-variable/inter";
import "./index.css";
import { blockSwitching, followAccountSwitches, promoteNextAccount } from "./accountSwitch";
import { App } from "./App";
import { installUpdateCheck } from "./appVersion";
import { installRemovalMessages, removedWhileClosed, signalDeviceRemoved } from "./deviceRemoval";
import { finishWipeOnLoad, followWipesInOtherTabs, wipeAccountQuietly } from "./deviceWipe";
import { installLogo } from "./logo";
import { installNotificationClicks, refreshWorker } from "./notifications/push";
import { mirrorSignedIn } from "./notifications/workerState";
import { migrateMediaOnLoad } from "./storageMigration";
import { callHoldsTab } from "./session";
import { installTheme } from "./theme";

// Before anything reads storage: an interrupted logout is finished, and what an old logout
// left behind is cleared, so the first screen never sees another account's data.
const finishing = finishWipeOnLoad();
// The worker learns who is signed in once storage has settled (a finished wipe signs out).
void Promise.resolve(finishing)
  .catch(() => undefined)
  .then(() => mirrorSignedIn());
followWipesInOtherTabs();
// Another tab opening another account locks this one onto it: one open account per browser.
followAccountSwitches();
// A call needs this account's socket: no switch, and no Add account, while one rings or runs.
blockSwitching(() => (callHoldsTab() ? "End the call to switch accounts" : null));
installTheme();
installLogo();
// A notification click routes to its chat — also the one that opened this window.
installNotificationClicks();
// The worker relays "this browser was removed from the account" to every open tab.
installRemovalMessages();
// Asks whether a newer build is deployed: on load, and again while the tab stays open.
installUpdateCheck();
// A worker from an older build handles removal pushes the old way: fetch the new one now.
refreshWorker();

/** A kept account's removal found at load is erased before the first render, but not for longer than this. */
const KEPT_WIPE_WAIT_MS = 5000;

const root = createRoot(document.getElementById("root")!);
// A removal that arrived while no tab was open left a marker (Cache Storage, which the worker
// can reach). Look before the first render, so the first screen is the wipe, not the account.
// A kept account that was removed is erased quietly first; one that takes longer finishes in the
// background (or, if the tab closes, on the next load through its wipe marker).
void removedWhileClosed().then(async (removed) => {
  if (removed && removed.kept.length > 0) {
    await Promise.resolve(finishing).catch(() => undefined);
    const quiet = (async () => {
      for (const kept of removed.kept) await wipeAccountQuietly(kept.userId).catch(() => []);
    })();
    let timer = 0;
    await Promise.race([quiet, new Promise((resolve) => (timer = window.setTimeout(resolve, KEPT_WIPE_WAIT_MS)))]);
    window.clearTimeout(timer);
  }
  if (removed?.signal) signalDeviceRemoved(removed.signal.reason, removed.signal.userId);
  // Media of a browser from before per-account storage moves into its account's database once
  // nothing is being wiped (plan §5.5). The page does not wait for it.
  else void Promise.resolve(finishing).catch(() => undefined).then(() => migrateMediaOnLoad());
  // Nobody open (the open account logged out or was removed): the next signed-in account opens,
  // locked, instead of the welcome page.
  promoteNextAccount();
  root.render(
    <StrictMode>
      <BrowserRouter>
        <App />
      </BrowserRouter>
    </StrictMode>,
  );
});
