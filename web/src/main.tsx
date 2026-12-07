// First of all, before any module reads storage while it loads (session.ts does): move a browser
// from the legacy layout to per-account names (docs/web-account-storage-plan.md §5).
import "./storageBoot";
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { BrowserRouter } from "react-router-dom";
import "@fontsource-variable/inter";
import "./index.css";
import { App } from "./App";
import { installUpdateCheck } from "./appVersion";
import { installRemovalMessages, removedWhileClosed, signalDeviceRemoved } from "./deviceRemoval";
import { finishWipeOnLoad, followWipesInOtherTabs } from "./deviceWipe";
import { installLogo } from "./logo";
import { installNotificationClicks } from "./notifications/push";
import { migrateMediaOnLoad } from "./storageMigration";
import { installTheme } from "./theme";

// Before anything reads storage: an interrupted logout is finished, and what an old logout
// left behind is cleared, so the first screen never sees another account's data.
const finishing = finishWipeOnLoad();
followWipesInOtherTabs();
installTheme();
installLogo();
// A notification click routes to its chat — also the one that opened this window.
installNotificationClicks();
// The worker relays "this browser was removed from the account" to every open tab.
installRemovalMessages();
// Asks whether a newer build is deployed: on load, and again while the tab stays open.
installUpdateCheck();

const root = createRoot(document.getElementById("root")!);
// A removal that arrived while no tab was open left a marker (Cache Storage, which the worker
// can reach). Look before the first render, so the first screen is the wipe, not the account.
void removedWhileClosed().then((removed) => {
  if (removed) signalDeviceRemoved(removed.reason);
  // Media of a browser from before per-account storage moves into its account's database once
  // nothing is being wiped (plan §5.5). The page does not wait for it.
  else void Promise.resolve(finishing).catch(() => undefined).then(() => migrateMediaOnLoad());
  root.render(
    <StrictMode>
      <BrowserRouter>
        <App />
      </BrowserRouter>
    </StrictMode>,
  );
});
