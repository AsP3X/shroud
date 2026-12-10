import { useCallback, useEffect, useRef, useState } from "react";
import { Navigate, Route, Routes, useLocation, useNavigate } from "react-router-dom";
import { onAccountsChanged } from "./accountSwitch";
import { forgetAwaitingPhrase } from "./awaitingPhrase";
import { hasIdentity } from "./crypto/store";
import { isVaultOpen } from "./crypto/vault";
import { hasPin, needsPhrase } from "./crypto/vaultAccess";
import { DeviceWipeDialog } from "./components/DeviceWipeDialog";
import { UpdateBanner } from "./components/UpdateBanner";
import {
  clearRemovalMarker,
  onDeviceRemoved,
  pendingRemovalReason,
  removalPending,
  watchForRemoval,
} from "./deviceRemoval";
import { finishWipeOnLoad, wipeAccountQuietly } from "./deviceWipe";
import { AppShell } from "./screens/AppShell";
import { Auth } from "./screens/Auth";
import { SignUp } from "./screens/SignUp";
import { Unlock } from "./screens/Unlock";
import { Welcome } from "./screens/Welcome";
import { storageSealed } from "./storageSeal";
import { installAutoLock, isLocked, loadSession, storedSessionMeta } from "./session";
import type { Session } from "./api/client";

export function App() {
  const navigate = useNavigate();
  const location = useLocation();
  // Create an account, reached from Add account (which keeps to the limit): the open account
  // stays signed in beside it. Not re-checked here: the new account counts once it is saved.
  const addingSignUp = Boolean((location.state as { adding?: boolean } | null)?.adding);
  // A switch changes which account `shroud.session` names: read it again.
  const [, setAccountsVersion] = useState(0);
  useEffect(() => onAccountsChanged(() => setAccountsVersion((n) => n + 1)), []);
  const loaded = loadSession();
  // The wipe drops the token before its first step, so a closed tab cannot come back signed
  // in. Hold the session we already had: a re-render in the middle would otherwise read an
  // empty store and unmount the wipe onto the welcome screen.
  const held = useRef<Session | null>(loaded);
  if (loaded) held.current = loaded;
  const sealing = storageSealed();
  const session = loaded ?? (sealing ? held.current : null);
  const keyed = sealing
    ? Boolean(session)
    : Boolean(session && hasIdentity(session.user.id) && !needsPhrase(session.user.id));
  // Nothing on disk is readable without the vault key, so a closed vault is a locked app —
  // a reload included: the key only ever lives in this page's memory.
  const locked = sealing ? false : isLocked() || Boolean(session && !isVaultOpen(session.user.id));
  const needsPinSetup = sealing ? false : Boolean(keyed && session && !hasPin(session.user.id));
  const sessionToken = session?.token;

  /*
   * This browser was removed from the account on another device. The chat shell handles that
   * itself while it is mounted; anywhere else — locked, choosing a PIN, entering the phrase,
   * or a load that found the worker's marker — the wipe runs here, in place of every screen.
   * The snapshot names the account (the token, if this page has one, ends the server session).
   * A removal of another account kept in this browser erases that account quietly: no dialog,
   * and the screen stays as it is.
   */
  const [removal, setRemoval] = useState<{ session: Session; accountDeleted: boolean } | null>(() => {
    if (!removalPending()) return null;
    const session = loadSession() ?? storedSessionMeta();
    if (!session) return null;
    return { session, accountDeleted: pendingRemovalReason() === "account_deleted" };
  });
  const [, setQuietWipes] = useState(0);
  const removed = useCallback((reason?: string | null, userId?: string | null) => {
    const snapshot = loadSession() ?? storedSessionMeta();
    const named = userId?.toLowerCase() ?? null;
    if (named !== null && named !== snapshot?.user.id.toLowerCase()) {
      // What a quiet wipe cannot finish now, the next load's leftover rule does.
      void wipeAccountQuietly(named)
        .catch(() => [])
        .then(() => setQuietWipes((n) => n + 1));
      return;
    }
    if (!snapshot) {
      // Nobody is signed in here. Data without a session (a sign-in screen reached after the
      // removal cleared the session, or chats waiting for their phrase) goes the way an
      // interrupted wipe does.
      forgetAwaitingPhrase();
      void (finishWipeOnLoad() ?? Promise.resolve()).then(() => clearRemovalMarker());
      return;
    }
    const accountDeleted = reason === "account_deleted";
    setRemoval((current) => current ?? { session: snapshot, accountDeleted });
  }, []);
  useEffect(() => onDeviceRemoved("app", removed), [removed]);

  // Ask the server, with each stored token hash, whether this browser was removed from that
  // account: locked, the token is sealed; kept accounts have no session in this page at all.
  // Unlocked in the shell, the signed-in account hears of its own removal from the server.
  const inShell = Boolean(session && keyed && !locked && !needsPinSetup);
  const probing = !sealing && !removal;
  const skipUserId = inShell && session ? session.user.id : null;
  useEffect(() => {
    if (!probing) return;
    return watchForRemoval(removed, skipUserId);
  }, [probing, skipUserId, removed]);

  useEffect(() => {
    if (!sessionToken || !keyed || needsPinSetup || removal) return;
    return installAutoLock(() => {
      // Already there (a switch just opened another account, with the route state saying which
      // it came from): a second visit would drop that state.
      if (window.location.pathname === "/unlock") return;
      navigate("/unlock", { replace: true });
    });
  }, [sessionToken, keyed, needsPinSetup, navigate, removal]);

  // No routes behind it: they would follow the emptied store into the shell or the welcome
  // screen mid-wipe. The dialog ends with a reload onto the welcome screen.
  if (removal) {
    return (
      <DeviceWipeDialog session={removal.session} reason={removal.accountDeleted ? "accountDeleted" : "removed"} />
    );
  }

  return (
    <>
      <Routes>
        <Route
          path="/"
          element={
            session ? (
              <Navigate to={!keyed ? "/login" : locked || needsPinSetup ? "/unlock" : "/app"} replace />
            ) : (
              <Welcome />
            )
          }
        />
        {/* The same page for a browser that already has an account, with the way into the app instead of the ways in. */}
        <Route path="/about" element={<Welcome signedIn={Boolean(session)} />} />
        <Route
          path="/login"
          element={
            !session || !keyed ? (
              <Auth />
            ) : locked || needsPinSetup ? (
              <Navigate to="/unlock" replace />
            ) : (
              <Navigate to="/app" replace />
            )
          }
        />
        {/* Another account beside the open one (docs/web-account-switching-plan.md §7). */}
        <Route path="/add-account" element={session ? <Auth adding /> : <Navigate to="/login" replace />} />
        <Route
          path="/signup"
          element={
            addingSignUp && session ? (
              <SignUp />
            ) : keyed ? (
              <Navigate to="/app" replace />
            ) : session ? (
              <Navigate to="/login" replace />
            ) : (
              <SignUp />
            )
          }
        />
        <Route
          path="/unlock"
          element={session && keyed ? <Unlock /> : <Navigate to={session ? "/login" : "/"} replace />}
        />
        <Route
          path="/app"
          element={
            !session ? (
              <Navigate to="/" replace />
            ) : !keyed ? (
              <Navigate to="/login" replace />
            ) : locked || needsPinSetup ? (
              <Navigate to="/unlock" replace />
            ) : (
              <AppShell session={session} />
            )
          }
        />
        <Route path="*" element={<Navigate to="/" replace />} />
      </Routes>
      {/* Over the sign-in and lock screens as well as the chats. */}
      <UpdateBanner />
    </>
  );
}
