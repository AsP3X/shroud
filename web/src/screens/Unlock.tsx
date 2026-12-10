import { useCallback, useEffect, useRef, useState } from "react";
import { ArrowLeft, Check, Delete, KeyRound, Lock, LockOpen, ShieldCheck } from "lucide-react";
import { useLocation, useNavigate } from "react-router-dom";
import { api } from "../api/client";
import { sessionUserId } from "../accountStorage";
import { openAccount, signedInAccounts, switchBlockedBy } from "../accountSwitch";
import { AccountSwitcher } from "../components/AccountSwitcher";
import { RollLine } from "../components/RollLine";
import { SNAP, reducedMotion } from "../motion/spring";
import { askSessionRemoved, readTokenHash, signalDeviceRemoved } from "../deviceRemoval";
import { Avatar } from "../components/Avatar";
import { BrandMark } from "../components/BrandMark";
import { abandonPin, clearPin, hasPin, pinLength, setPin, unlockWithPin } from "../crypto/vaultAccess";
import { clearSession, loadSession, setLocked, touchLastActive } from "../session";

const PIN_LEN = 6;
const KEYS = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "", "0", "del"] as const;

/* The unlock choreography from `Locked — Unlock Animation` in the design files:
   Verified (badge opens, chips decrypt, dots go green) → Release (rings ripple out, the
   mark lifts, copy and card settle away) → the shell takes over. */
const VERIFIED_MS = 300;
const RELEASE_MS = 340;

type Choreography = "idle" | "verified" | "releasing";

/** Asked before the session is dropped: a removed browser is wiped, not sent to sign in. */
async function removedFromAccount(): Promise<boolean> {
  const hash = readTokenHash();
  if (!hash) return false;
  const status = await askSessionRemoved(hash);
  if (!status?.removed) return false;
  signalDeviceRemoved(status.reason, sessionUserId());
  return true;
}

/** Who was open before a switch: the screen offers the way back to it. */
type SwitchedFrom = { userId: string; username: string };

/**
 * A switch from the account menu, waiting for this screen. Route state alone isn't enough: the
 * app's own redirect to /unlock (it sees the new account locked) can replace the entry and drop it.
 */
let pendingSwitch: { to: string; from: SwitchedFrom } | null = null;

/** Notes the account a menu switch came from, for the lock screen that opens `to`; null forgets it. */
export function noteSwitchedFrom(to: string, from: SwitchedFrom | null): void {
  pendingSwitch = from ? { to: to.toLowerCase(), from } : null;
}

/** The pending switch's origin when it was for `userId`; read only, cleared once the screen is up. */
function pendingSwitchFor(userId: string | undefined): SwitchedFrom | null {
  return pendingSwitch && userId && pendingSwitch.to === userId.toLowerCase() ? pendingSwitch.from : null;
}

export function Unlock() {
  const navigate = useNavigate();
  const location = useLocation();
  const session = loadSession();
  const routeFrom =
    (location.state as { switchedFrom?: SwitchedFrom } | null)?.switchedFrom ?? pendingSwitchFor(session?.user.id);
  const [switchedFrom, setSwitchedFrom] = useState<SwitchedFrom | null>(routeFrom);
  // A switch from the account menu can land after this screen is up (the locked account's own
  // redirect gets here first): take the account it came from whenever the route brings one.
  useEffect(() => {
    if (routeFrom) setSwitchedFrom(routeFrom);
    pendingSwitch = null;
  }, [location.key]);
  const card = useRef<HTMLDivElement>(null);
  const creating = Boolean(session && !hasPin(session.user.id));
  const [phase, setPhase] = useState<"enter" | "confirm">("enter");
  const [pin, setPinValue] = useState("");
  const [firstPin, setFirstPin] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [shake, setShake] = useState(false);
  const [ready, setReady] = useState(false);
  const [choreography, setChoreography] = useState<Choreography>("idle");
  const [confirmReset, setConfirmReset] = useState(false);
  const inflight = useRef(false);
  const busyRef = useRef(false);
  busyRef.current = busy;
  /** Phrase reset is underway. A PIN try still in flight must not open the app or sign out again. */
  const leaving = useRef(false);
  /** Bumped when phrase reset starts, so that in-flight PIN try ignores its own result. */
  const pinAttempt = useRef(0);
  /* False once the screen is gone, so a choreography that outlives it does not navigate. */
  const mounted = useRef(true);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);

  // Another account opened here (a switch): its PIN starts empty, and nothing of the last one's
  // attempt carries over.
  const shownUser = session?.user.id;
  const firstShown = useRef(shownUser);
  useEffect(() => {
    if (shownUser === firstShown.current) return;
    firstShown.current = shownUser;
    pinAttempt.current += 1;
    inflight.current = false;
    setPinValue("");
    setFirstPin("");
    setPhase("enter");
    setError(null);
    setConfirmReset(false);
  }, [shownUser]);

  const fail = useCallback((message: string) => {
    setError(message);
    setShake(true);
    setPinValue("");
    window.setTimeout(() => setShake(false), 420);
  }, []);

  useEffect(() => {
    const id = window.requestAnimationFrame(() => setReady(true));
    return () => window.cancelAnimationFrame(id);
  }, []);

  /* Plays Verified → Release, then hands over to the shell. Under Reduce Motion the CSS
     collapses both steps to instant, so the timers only delay a plain route change. */
  const enterApp = useCallback(async () => {
    if (leaving.current || !mounted.current) return;
    setBusy(true);
    setChoreography("verified");
    await new Promise((resolve) => window.setTimeout(resolve, VERIFIED_MS));
    if (!mounted.current || leaving.current) return;
    setChoreography("releasing");
    await new Promise((resolve) => window.setTimeout(resolve, RELEASE_MS));
    if (!mounted.current || leaving.current) return;
    setLocked(false);
    touchLastActive(true);
    navigate("/app", { replace: true });
  }, [navigate]);

  useEffect(() => {
    const userId = session?.user.id;
    if (!userId || leaving.current || inflight.current) return;

    if (creating && pin.length === PIN_LEN && phase === "enter") {
      const timer = window.setTimeout(() => {
        setFirstPin(pin);
        setPinValue("");
        setPhase("confirm");
        setError(null);
      }, 180);
      return () => window.clearTimeout(timer);
    }

    if (creating && pin.length === PIN_LEN && phase === "confirm") {
      const timer = window.setTimeout(() => {
        void (async () => {
          if (inflight.current) return;
          inflight.current = true;
          try {
            if (pin !== firstPin) {
              setPhase("enter");
              setFirstPin("");
              fail("PINs did not match. Try again.");
              return;
            }
            await setPin(userId, pin);
            await enterApp();
          } catch {
            fail("Could not store the PIN. Open Shroud over HTTPS (or localhost).");
            setBusy(false);
          } finally {
            inflight.current = false;
          }
        })();
      }, 180);
      return () => window.clearTimeout(timer);
    }

    if (creating) return;
    if (pin.length < 4) return;
    // A vault PIN costs a key derivation per try, so wait for all of its digits.
    const expected = pinLength(userId);
    if (expected !== null && pin.length !== expected) return;

    const wait = pin.length === PIN_LEN ? 40 : 320;
    const timer = window.setTimeout(() => {
      void (async () => {
        if (inflight.current || leaving.current) return;
        const attempt = pinAttempt.current;
        inflight.current = true;
        try {
          const result = await unlockWithPin(userId, pin);
          // Phrase reset may have started while this PIN was still being checked.
          if (attempt !== pinAttempt.current || !mounted.current || leaving.current) return;
          if (result.ok) {
            await enterApp();
            return;
          }
          if (result.kind === "gone") {
            // Removing this browser deletes the PIN guard too: that is a wipe, not a PIN
            // problem, and the session must stay for the wipe to name it.
            if (await removedFromAccount()) return;
            // Too many wrong PINs: the server deleted its half of the key. The token is sealed
            // in the vault too, so the way back is a full sign-in and the phrase.
            const username = session?.user.username;
            clearSession();
            navigate("/login", { replace: true, state: { notice: result.message, username } });
            return;
          }
          if (result.kind === "offline" || pin.length >= PIN_LEN) fail(result.message);
        } finally {
          if (attempt === pinAttempt.current) inflight.current = false;
        }
      })();
    }, wait);
    return () => window.clearTimeout(timer);
  }, [pin, creating, phase, firstPin, session?.user.id, fail, enterApp]);

  useEffect(() => {
    function onKey(event: KeyboardEvent) {
      if (busyRef.current) return;
      if (event.metaKey || event.ctrlKey || event.altKey) return;
      if (event.key >= "0" && event.key <= "9") {
        event.preventDefault();
        setError(null);
        setPinValue((p) => (p + event.key).slice(0, PIN_LEN));
      } else if (event.key === "Backspace") {
        event.preventDefault();
        setPinValue((p) => p.slice(0, -1));
        setError(null);
      }
    }
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  if (!session) return null;

  function pushDigit(digit: string) {
    if (busy) return;
    setError(null);
    setPinValue((p) => (p + digit).slice(0, PIN_LEN));
  }

  function popDigit() {
    if (busy) return;
    setPinValue((p) => p.slice(0, -1));
    setError(null);
  }

  /* "Forgot PIN": delete the server's pepper, then drop the PIN wrap and the session. The
     phrase step opens the vault with its history key, and a fresh PIN is chosen on the way back.
     The pepper has to go first: a copy of this browser could still unlock until it does, and
     the token is sealed, so this screen cannot call logout. The next login revokes that session. */
  async function resetWithPhrase() {
    if (!session || leaving.current) return;
    // A PIN check may already be in flight. It keeps running, and its result is ignored.
    pinAttempt.current += 1;
    leaving.current = true;
    inflight.current = true;
    setBusy(true);
    setError(null);
    if (await removedFromAccount()) return;
    try {
      await abandonPin(session.user.id);
    } catch {
      inflight.current = false;
      leaving.current = false;
      setBusy(false);
      setError("Can’t reach Shroud to turn off the PIN. Try again.");
      return;
    }
    if (!mounted.current) return;
    // Unlocked (no vault yet) the token is still here. Locked, it is sealed and this is a no-op.
    if (session.token) {
      void api.logout(session.token).catch(() => {
        /* still drop the local token, as Auth does */
      });
    }
    clearPin(session.user.id);
    clearSession();
    navigate("/login", { replace: true });
  }

  /** Opens another signed-in account here, locked: its own PIN comes next (plan §5). */
  function pickAccount(userId: string): boolean {
    if (!session || busy) return false;
    const from = { userId: session.user.id.toLowerCase(), username: session.user.username };
    const outcome = openAccount(userId);
    if (outcome === "opened") {
      setSwitchedFrom(switchedFrom?.userId === userId ? null : from);
      if (!reducedMotion()) {
        card.current?.animate([{ transform: "scale(1)" }, { transform: "scale(0.982)", offset: 0.3 }, { transform: "scale(1)" }], {
          duration: SNAP.ms,
          easing: "ease-out",
        });
      }
      return true;
    }
    if (outcome === "expired") {
      // Signed out now, its chats kept for its phrase: logging in again beside this account
      // brings it back. (The login page would only send an open account back here.)
      const away = accounts.find((account) => account.userId === userId)?.username;
      navigate("/add-account", {
        state: {
          fromLock: true,
          username: away,
          notice: "That account was away for more than 14 days. Log in with its password and encryption phrase.",
        },
      });
      return false;
    }
    if (outcome === "busy") setError(switchBlockedBy() ?? "Can’t switch accounts right now.");
    return false;
  }

  const accounts = signedInAccounts();
  const username = session.user.username;
  const verified = choreography !== "idle";
  const switching = Boolean(switchedFrom) && !creating;
  const title =
    creating && phase === "confirm"
      ? "Confirm your PIN"
      : creating
        ? "Choose a PIN"
        : switching
          ? `Switch to @${username}`
          : "Chats are locked";
  const lede =
    creating && phase === "confirm"
      ? "Enter the same 6 digits again."
      : creating
        ? "This PIN encrypts and unlocks Shroud in this browser. Idle and hidden tabs lock after 5 minutes."
        : switching
          ? `Enter the PIN @${username} chose on this browser. @${switchedFrom!.username}’s chats are locked until you switch back.`
          : "Your messages stay encrypted in this browser until you unlock them. Idle and hidden tabs lock after 5 minutes.";
  const cardLabel = creating
    ? phase === "confirm"
      ? "Repeat the 6 digits"
      : "Pick 6 digits"
    : switching
      ? `Enter @${username}’s PIN`
      : "Enter your 6-digit PIN";

  return (
    <div
      className={`lock-screen${ready ? " in" : ""}${verified ? " is-verified" : ""}${
        choreography === "releasing" ? " is-releasing" : ""
      }`}
    >
      <div className="lock-hero-col">
        <div className="lock-stage" aria-hidden="true">
          <span className="lock-ring lock-ring-outer" />
          <span className="lock-ring lock-ring-mid" />
          <span className="lock-ring lock-ring-inner" />
          <span className="lock-chip lock-chip-locked">
            {verified ? <LockOpen size={13} /> : <Lock size={13} />}
            <span>{verified ? "Hey! 👋" : "•••• ••••"}</span>
          </span>
          <span className="lock-chip lock-chip-sealed">
            {verified ? <Check size={14} /> : <ShieldCheck size={14} />}
            <span>{verified ? "Unlocked" : "Sealed"}</span>
          </span>
          <span className="lock-mark">
            <BrandMark size={100} />
          </span>
          <span className="lock-badge">
            {verified ? <LockOpen size={18} strokeWidth={2.25} /> : <Lock size={18} strokeWidth={2.25} />}
          </span>
        </div>

        {!creating && accounts.length > 1 && !verified ? (
          <AccountSwitcher
            accounts={accounts}
            onPick={pickAccount}
            onAdd={() => navigate("/add-account", { state: { fromLock: true } })}
          />
        ) : (
          <span className="lock-account">
            <Avatar name={username} seed={session.user.id} size="sm" />
            <span>@{username}</span>
            <span className="sr-only">is signed in</span>
          </span>
        )}
        <h1>
          <RollLine text={title} />
        </h1>
        <p className="lede">
          <RollLine text={lede} />
        </p>
        <p className="lock-trust">
          <KeyRound size={12} aria-hidden="true" />
          {accounts.length > 1 ? "Each account here has its own PIN" : "Keys never leave this browser"}
        </p>
        {switching && switchedFrom ? (
          <button
            type="button"
            className="lock-back"
            disabled={busy}
            onPointerDown={(event) => {
              if (event.button !== 0) return;
              event.preventDefault();
              pickAccount(switchedFrom.userId);
            }}
            onKeyDown={(event) => {
              if (event.key !== "Enter" && event.key !== " ") return;
              event.preventDefault();
              pickAccount(switchedFrom.userId);
            }}
          >
            <ArrowLeft size={14} aria-hidden="true" />
            Back to @{switchedFrom.username}
          </button>
        ) : null}
      </div>

      <div className="lock-card" ref={card}>
        <p className="lock-card-label">
          <RollLine text={cardLabel} />
        </p>
        <div
          className={`lock-dots${shake ? " shake" : ""}`}
          role="img"
          aria-label={`${pin.length} of ${PIN_LEN} digits entered`}
        >
          {Array.from({ length: PIN_LEN }, (_, i) => (
            <span
              key={i}
              className={`lock-dot${i < pin.length || verified ? " filled" : ""}`}
              style={{ transitionDelay: `${i * 30}ms` }}
            />
          ))}
        </div>
        {error ? (
          <p className="lock-err" role="alert">
            {error}
          </p>
        ) : (
          <p className="lock-hint">Type on your keyboard or use the keypad</p>
        )}

        <div className="lock-pad">
          {KEYS.map((key, i) =>
            key === "" ? (
              <span key={`empty-${i}`} className="lock-key ghost" />
            ) : key === "del" ? (
              <button
                key="del"
                type="button"
                className="lock-key del"
                aria-label="Delete"
                disabled={busy || pin.length === 0}
                onClick={popDigit}
              >
                <Delete size={22} />
              </button>
            ) : (
              <button
                key={key}
                type="button"
                className="lock-key"
                disabled={busy}
                onClick={() => pushDigit(key)}
              >
                {key}
              </button>
            ),
          )}
        </div>

        {creating ? null : confirmReset ? (
          <p className="lock-reset">
            This logs you out of this browser. Your chats come back once you sign in with
            your encryption phrase.
            <span>
              <button type="button" className="auth-link" onClick={resetWithPhrase} disabled={busy}>
                Continue
              </button>
              <button
                type="button"
                className="auth-link muted"
                onClick={() => setConfirmReset(false)}
                disabled={busy}
              >
                Cancel
              </button>
            </span>
          </p>
        ) : (
          <button
            type="button"
            className="auth-link lock-phrase"
            onClick={() => setConfirmReset(true)}
            disabled={busy}
          >
            Use encryption phrase instead
          </button>
        )}
      </div>
    </div>
  );
}
