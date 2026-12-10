import { useCallback, useEffect, useLayoutEffect, useRef, useState, type KeyboardEvent } from "react";
import { Check, ChevronDown, UserPlus } from "lucide-react";
import { canAddAccount, type SignedInAccount } from "../accountSwitch";
import { displayName } from "../format";
import { flyTo, snapshot, takeHandOff, type Snapshot } from "../motion/fly";
import { CLOSE_EASE, CLOSE_MS, SNAP, reducedMotion } from "../motion/spring";
import { AccountSheet, type AccountSheetHandle } from "./AccountSheet";
import { Avatar } from "./Avatar";
import { RollLine } from "./RollLine";

/** The list's width; the chip grows into it. */
const PANEL_W = 248;
/** Where the rail gives way to the tab bar: the list becomes a bottom sheet. */
const PHONE = "(max-width: 900px)";

/**
 * The lock screen's account chip, with several accounts signed in on this browser: pressed, it
 * grows into the list of them ("Desktop — Unlock · Choose account", "Motion — Account switch"
 * sequences 1 and 2). On a phone it opens a bottom sheet instead (AccountSheet). Picking another
 * account asks the parent to open it; the picked avatar then flies into the chip. Closes on the
 * chip, Escape, or any press outside.
 */
export function AccountSwitcher({
  accounts,
  onPick,
  onAdd,
}: {
  /** The open account first (`signedInAccounts()`). */
  accounts: SignedInAccount[];
  /** Opens that account; false when it did not (the chip stays as it is). */
  onPick: (userId: string) => boolean;
  /** Goes to Add account; the row shows only while there is room for one more. */
  onAdd: () => void;
}) {
  const current = accounts[0];
  const [expanded, setExpanded] = useState(false);
  const chip = useRef<HTMLButtonElement>(null);
  const chipAvatar = useRef<HTMLSpanElement>(null);
  const panel = useRef<HTMLDivElement>(null);
  const chevron = useRef<HTMLSpanElement>(null);
  /** The picked avatar, on its way into the chip once the chip shows the new account. */
  const flight = useRef<Snapshot | null>(null);
  const closing = useRef(false);
  const sheet = useRef<AccountSheetHandle>(null);
  const [phone, setPhone] = useState(() => typeof matchMedia === "function" && matchMedia(PHONE).matches);

  useEffect(() => {
    if (typeof matchMedia !== "function") return;
    const query = matchMedia(PHONE);
    const onChange = () => {
      setPhone(query.matches);
      // The open list belongs to the other layout: put it away rather than morph between them.
      setExpanded(false);
    };
    query.addEventListener("change", onChange);
    return () => query.removeEventListener("change", onChange);
  }, []);

  /** Where the panel starts and ends: clipped to the chip, then the whole list centred under it. */
  const geometry = useCallback(() => {
    const c = chip.current!.getBoundingClientRect();
    const h = panel.current!.offsetHeight;
    return {
      folded: `inset(0px ${PANEL_W - c.width}px ${h - c.height}px 0px round ${c.height / 2}px)`,
      unfolded: "inset(0px 0px 0px 0px round 14px)",
      shift: `translateX(${c.width / 2 - PANEL_W / 2}px)`,
    };
  }, []);

  useLayoutEffect(() => {
    const node = panel.current;
    if (!expanded || !node) return;
    const g = geometry();
    node.style.transform = g.shift;
    if (reducedMotion() || typeof node.animate !== "function") return;
    node.animate([{ clipPath: g.folded, transform: "translateX(0)" }, { clipPath: g.unfolded, transform: g.shift }], {
      duration: SNAP.ms,
      easing: SNAP.easing,
    });
    chevron.current?.animate([{ transform: "rotate(0)" }, { transform: "rotate(180deg)" }], { duration: 200, easing: CLOSE_EASE, fill: "forwards" });
    node.querySelectorAll<HTMLElement>(".acct-row, .acct-sep").forEach((row, i) =>
      row.animate([{ opacity: 0, transform: "translateY(-6px)" }, { opacity: 1, transform: "none" }], {
        duration: 180,
        delay: 40 + i * 24,
        easing: CLOSE_EASE,
        fill: "backwards",
      }),
    );
  }, [expanded, geometry]);

  const closePanel = useCallback(() => {
    const node = panel.current;
    if (!node || closing.current) return;
    closing.current = true;
    const done = () => {
      closing.current = false;
      setExpanded(false);
    };
    if (reducedMotion() || typeof node.animate !== "function") {
      done();
      return;
    }
    const g = geometry();
    node.querySelectorAll<HTMLElement>(".acct-row, .acct-sep").forEach((row) =>
      row.animate([{ opacity: 1 }, { opacity: 0 }], { duration: 90, easing: CLOSE_EASE, fill: "forwards" }),
    );
    chevron.current?.animate([{ transform: "rotate(180deg)" }, { transform: "rotate(0)" }], { duration: 160, easing: CLOSE_EASE, fill: "forwards" });
    const shrink = node.animate([{ clipPath: g.unfolded, transform: g.shift }, { clipPath: g.folded, transform: "translateX(0)" }], {
      duration: CLOSE_MS,
      easing: CLOSE_EASE,
      fill: "forwards",
    });
    shrink.onfinish = done;
    shrink.oncancel = done;
  }, [geometry]);

  const close = useCallback(() => {
    if (phone) sheet.current?.close();
    else closePanel();
  }, [phone, closePanel]);

  // A press anywhere outside closes it, and so does Escape; focus goes back to the chip.
  useEffect(() => {
    if (!expanded) return;
    const onDown = (event: PointerEvent) => {
      const box = phone ? sheet.current?.element() : panel.current;
      // The sheet's scrim closes it itself.
      if (phone && (event.target as Element | null)?.closest?.(".acct-sheet-layer")) return;
      if (!box?.contains(event.target as Node)) close();
    };
    const onKey = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape") return;
      event.preventDefault();
      close();
      chip.current?.focus();
    };
    document.addEventListener("pointerdown", onDown, true);
    document.addEventListener("keydown", onKey);
    if (!phone) panel.current?.querySelector<HTMLElement>(".acct-row:not([aria-checked='true'])")?.focus();
    return () => {
      document.removeEventListener("pointerdown", onDown, true);
      document.removeEventListener("keydown", onKey);
    };
  }, [expanded, close, phone]);

  // Arrived from the account menu: the avatar it left on screen flies into the chip, folded into
  // the avatar's circle until it lands, and the chip unfolds out of it (sequence 4).
  useLayoutEffect(() => {
    const shot = takeHandOff();
    const node = chip.current;
    const target = chipAvatar.current;
    if (!shot) return;
    if (!node || !target) {
      shot.clone.remove();
      return;
    }
    const a = target.getBoundingClientRect();
    const c = node.getBoundingClientRect();
    const circle = `inset(${a.top - c.top}px ${c.right - a.right}px ${c.bottom - a.bottom}px ${a.left - c.left}px round ${a.width / 2}px)`;
    const whole = `inset(0px 0px 0px 0px round ${c.height / 2}px)`;
    const animates = !reducedMotion() && typeof node.animate === "function";
    const folded = animates ? node.animate([{ clipPath: circle }, { clipPath: circle }], { duration: 1, fill: "forwards" }) : null;
    void flyTo(shot, target).then(() => {
      folded?.cancel();
      if (animates) node.animate([{ clipPath: circle }, { clipPath: whole }], { duration: SNAP.ms, easing: SNAP.easing });
    });
  }, []);

  // The chip shows the picked account now: its avatar lands there.
  useLayoutEffect(() => {
    const shot = flight.current;
    flight.current = null;
    if (shot && chipAvatar.current) void flyTo(shot, chipAvatar.current);
  }, [current.userId]);

  function pick(account: SignedInAccount, row: HTMLElement) {
    if (account.open) {
      close();
      return;
    }
    const avatar = row.querySelector<HTMLElement>(".avatar");
    const shot = avatar ? snapshot(avatar) : null;
    close();
    flight.current = shot;
    if (!onPick(account.userId)) flight.current = null;
  }

  function onListKey(event: KeyboardEvent<HTMLDivElement>) {
    const rows = [...(panel.current?.querySelectorAll<HTMLElement>(".acct-row") ?? [])];
    const at = rows.indexOf(document.activeElement as HTMLElement);
    const step = event.key === "ArrowDown" ? 1 : event.key === "ArrowUp" ? -1 : 0;
    if (!step || rows.length === 0) return;
    event.preventDefault();
    rows[(at + step + rows.length) % rows.length].focus();
  }

  const face = (ref?: typeof chipAvatar) => (
    <>
      <span className="acct-chip-avatar" ref={ref}>
        <Avatar name={current.username} seed={current.userId} size="sm" />
      </span>
      <span className="acct-chip-handle">
        <RollLine text={`@${current.username}`} />
      </span>
    </>
  );

  return (
    <span className="acct-switch">
      <button
        ref={chip}
        type="button"
        className="lock-account acct-chip"
        aria-haspopup={phone ? "dialog" : "menu"}
        aria-expanded={expanded}
        aria-label={`@${current.username} is signed in. Switch account`}
        onPointerDown={(event) => {
          if (event.button !== 0) return;
          event.preventDefault();
          if (expanded) close();
          else setExpanded(true);
        }}
        onKeyDown={(event) => {
          if (event.key !== "Enter" && event.key !== " ") return;
          event.preventDefault();
          if (expanded) close();
          else setExpanded(true);
        }}
      >
        {face(chipAvatar)}
        <span className="acct-chevron" aria-hidden="true">
          <ChevronDown size={14} />
        </span>
      </button>
      {expanded && phone ? (
        <AccountSheet
          ref={sheet}
          accounts={accounts}
          canAdd={canAddAccount()}
          onPick={pick}
          onAdd={onAdd}
          onClosed={() => setExpanded(false)}
        />
      ) : null}
      {expanded && !phone ? (
        <div ref={panel} className="acct-panel">
          <div
            className="acct-panel-head"
            aria-hidden="true"
            onPointerDown={(event) => {
              if (event.button !== 0) return;
              event.preventDefault();
              close();
              chip.current?.focus();
            }}
          >
            {face()}
            <span className="acct-chevron">
              <span ref={chevron} className="acct-chevron-turn">
                <ChevronDown size={14} />
              </span>
            </span>
          </div>
          <div role="menu" aria-label="Accounts on this browser" className="acct-list" onKeyDown={onListKey}>
            {accounts.map((account) => (
              <button
                key={account.userId}
                type="button"
                role="menuitemradio"
                aria-checked={account.open}
                className={account.open ? "acct-row is-open" : "acct-row"}
                onPointerDown={(event) => {
                  if (event.button !== 0) return;
                  event.preventDefault();
                  pick(account, event.currentTarget);
                }}
                onKeyDown={(event) => {
                  if (event.key !== "Enter" && event.key !== " ") return;
                  event.preventDefault();
                  pick(account, event.currentTarget);
                }}
              >
                <Avatar name={account.username} seed={account.userId} size="sm" />
                <span className="acct-row-who">
                  <strong>{displayName(account.username)}</strong>
                  <span>@{account.username}</span>
                </span>
                {account.open ? <Check size={16} className="acct-row-check" aria-hidden="true" /> : null}
              </button>
            ))}
            {canAddAccount() ? (
              <button
                type="button"
                role="menuitem"
                className="acct-row acct-add"
                onPointerDown={(event) => {
                  if (event.button !== 0) return;
                  event.preventDefault();
                  onAdd();
                }}
                onKeyDown={(event) => {
                  if (event.key !== "Enter" && event.key !== " ") return;
                  event.preventDefault();
                  onAdd();
                }}
              >
                <UserPlus size={16} aria-hidden="true" />
                Add account
              </button>
            ) : null}
          </div>
        </div>
      ) : null}
    </span>
  );
}
