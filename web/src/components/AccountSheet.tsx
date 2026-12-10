import { useCallback, useEffect, useImperativeHandle, useLayoutEffect, useRef, type KeyboardEvent, type PointerEvent, type Ref } from "react";
import { createPortal } from "react-dom";
import { Check, ChevronRight, UserPlus } from "lucide-react";
import type { SignedInAccount } from "../accountSwitch";
import { displayName } from "../format";
import { CLOSE_EASE, CLOSE_MS, SNAP, reducedMotion } from "../motion/spring";
import { Avatar } from "./Avatar";

/** How far down a drag has to pull the sheet before letting go closes it. */
const DRAG_CLOSE_PX = 80;
/** A quick flick closes it too, however short: px per ms. */
const FLICK_SPEED = 0.5;

export type AccountSheetHandle = {
  /** Slides the sheet away, then reports `onClosed`. */
  close: () => void;
  /** The sheet itself, for "was this press inside it". */
  element: () => HTMLElement | null;
};

/**
 * The lock screen's account switcher on a phone ("Mobile — Unlock · Choose account"): a bottom
 * sheet over a dimmed screen instead of the list that grows out of the chip on a desktop. It rises
 * on the SNAP spring; the scrim, a drag down, or Escape (in the parent) close it.
 */
export function AccountSheet({
  ref,
  accounts,
  canAdd,
  onPick,
  onAdd,
  onClosed,
}: {
  ref: Ref<AccountSheetHandle>;
  accounts: SignedInAccount[];
  /** Room for one more: shows Add account. */
  canAdd: boolean;
  onPick: (account: SignedInAccount, row: HTMLElement) => void;
  onAdd: () => void;
  /** The sheet has gone; the parent unmounts it. */
  onClosed: () => void;
}) {
  const sheet = useRef<HTMLDivElement>(null);
  const scrim = useRef<HTMLDivElement>(null);
  const list = useRef<HTMLDivElement>(null);
  const closing = useRef(false);
  const drag = useRef<{ id: number; startY: number; lastY: number; lastT: number; speed: number } | null>(null);

  const animates = () => !reducedMotion() && typeof sheet.current?.animate === "function";

  /** Slides out from wherever the sheet is now (`from` px down, after a drag). */
  const close = useCallback(
    (from = 0) => {
      const node = sheet.current;
      if (!node || closing.current) return;
      closing.current = true;
      if (!animates()) {
        onClosed();
        return;
      }
      scrim.current?.animate([{ opacity: 1 }, { opacity: 0 }], { duration: CLOSE_MS, easing: CLOSE_EASE, fill: "forwards" });
      const out = node.animate([{ transform: `translateY(${from}px)` }, { transform: "translateY(100%)" }], {
        duration: CLOSE_MS + 40,
        easing: CLOSE_EASE,
        fill: "forwards",
      });
      out.onfinish = onClosed;
      out.oncancel = onClosed;
    },
    [onClosed],
  );

  useImperativeHandle(ref, () => ({ close: () => close(), element: () => sheet.current }), [close]);

  useLayoutEffect(() => {
    const node = sheet.current;
    if (!node || !animates()) return;
    node.animate([{ transform: "translateY(100%)" }, { transform: "translateY(0)" }], { duration: SNAP.ms, easing: SNAP.easing });
    scrim.current?.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 200, easing: CLOSE_EASE });
  }, []);

  useEffect(() => {
    list.current?.querySelector<HTMLElement>(".acct-sheet-row:not([aria-checked='true'])")?.focus();
  }, []);

  function onDragStart(event: PointerEvent<HTMLDivElement>) {
    if (event.button !== 0 || closing.current) return;
    drag.current = { id: event.pointerId, startY: event.clientY, lastY: event.clientY, lastT: event.timeStamp, speed: 0 };
    try {
      event.currentTarget.setPointerCapture(event.pointerId);
    } catch {
      /* the pointer is already gone: the drag simply ends on the next event */
    }
  }
  function onDragMove(event: PointerEvent<HTMLDivElement>) {
    const d = drag.current;
    if (!d || d.id !== event.pointerId || !sheet.current) return;
    const dt = Math.max(1, event.timeStamp - d.lastT);
    d.speed = (event.clientY - d.lastY) / dt;
    d.lastY = event.clientY;
    d.lastT = event.timeStamp;
    // Down follows the finger; up resists, so the sheet never leaves the bottom edge.
    const dy = event.clientY - d.startY;
    sheet.current.style.transform = `translateY(${dy > 0 ? dy : dy / 6}px)`;
  }
  function onDragEnd(event: PointerEvent<HTMLDivElement>) {
    const d = drag.current;
    if (!d || d.id !== event.pointerId || !sheet.current) return;
    drag.current = null;
    const dy = Math.max(0, event.clientY - d.startY);
    const node = sheet.current;
    node.style.transform = "";
    if (dy > DRAG_CLOSE_PX || d.speed > FLICK_SPEED) {
      close(dy);
      return;
    }
    if (dy > 0 && animates()) {
      node.animate([{ transform: `translateY(${dy}px)` }, { transform: "translateY(0)" }], { duration: SNAP.ms, easing: SNAP.easing });
    }
  }

  function onListKey(event: KeyboardEvent<HTMLDivElement>) {
    const rows = [...(list.current?.querySelectorAll<HTMLElement>("[role^='menuitem']") ?? [])];
    const at = rows.indexOf(document.activeElement as HTMLElement);
    const step = event.key === "ArrowDown" ? 1 : event.key === "ArrowUp" ? -1 : 0;
    if (!step || rows.length === 0) return;
    event.preventDefault();
    rows[(at + step + rows.length) % rows.length].focus();
  }

  return createPortal(
    <div className="acct-sheet-layer">
      <div
        ref={scrim}
        className="acct-sheet-scrim"
        aria-hidden="true"
        onPointerDown={(event) => {
          event.preventDefault();
          close();
        }}
      />
      <div ref={sheet} className="acct-sheet" role="dialog" aria-modal="true" aria-labelledby="acct-sheet-title">
        <div
          className="acct-sheet-grab"
          onPointerDown={onDragStart}
          onPointerMove={onDragMove}
          onPointerUp={onDragEnd}
          onPointerCancel={onDragEnd}
        >
          <span className="acct-sheet-handle" aria-hidden="true" />
          <h2 id="acct-sheet-title">Switch account</h2>
        </div>
        <div ref={list} role="menu" aria-label="Accounts on this browser" className="acct-sheet-list" onKeyDown={onListKey}>
          {accounts.map((account) => (
            <button
              key={account.userId}
              type="button"
              role="menuitemradio"
              aria-checked={account.open}
              className={account.open ? "acct-sheet-row is-open" : "acct-sheet-row"}
              onClick={(event) => onPick(account, event.currentTarget)}
            >
              <Avatar name={account.username} seed={account.userId} size="sm" />
              <span className="acct-row-who">
                <strong>{displayName(account.username)}</strong>
                <span>
                  @{account.username} · {account.open ? "current" : "PIN to switch"}
                </span>
              </span>
              {account.open ? (
                <Check size={18} className="acct-row-check" aria-hidden="true" />
              ) : (
                <ChevronRight size={16} className="set-chevron" aria-hidden="true" />
              )}
            </button>
          ))}
          {canAdd ? (
            <>
              <span className="acct-sheet-sep" aria-hidden="true" />
              <button type="button" role="menuitem" className="acct-sheet-row acct-sheet-add" onClick={onAdd}>
                <span className="acct-sheet-add-ico" aria-hidden="true">
                  <UserPlus size={18} />
                </span>
                Add account
              </button>
            </>
          ) : null}
        </div>
      </div>
    </div>,
    document.body,
  );
}
