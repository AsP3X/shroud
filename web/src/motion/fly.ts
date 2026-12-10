import { FLIGHT, reducedMotion, type Spring } from "./spring";

/*
 * An element flies from where it was to where its twin now is: a clone, measured before the
 * source goes, travels over everything and hands over to the target in the frame it lands — the
 * target is hidden until then and the clone stays fully opaque, so there is never a cross-fade.
 */

export type Snapshot = { clone: HTMLElement; rect: DOMRect };

/** Takes the source's picture and place now, before it is removed or re-rendered. */
export function snapshot(source: HTMLElement): Snapshot {
  const rect = source.getBoundingClientRect();
  const clone = source.cloneNode(true) as HTMLElement;
  clone.removeAttribute("id");
  clone.querySelectorAll("[id]").forEach((el) => el.removeAttribute("id"));
  clone.classList.add("fly-avatar");
  clone.setAttribute("aria-hidden", "true");
  clone.style.cssText = `left:${rect.left}px;top:${rect.top}px;width:${rect.width}px;height:${rect.height}px;font-size:${getComputedStyle(source).fontSize};opacity:1`;
  return { clone, rect };
}

/** Flies a snapshot onto `target` (hidden meanwhile). Resolves once the target shows again. */
export function flyTo(shot: Snapshot, target: HTMLElement, spring: Spring = FLIGHT): Promise<void> {
  const to = target.getBoundingClientRect();
  if (reducedMotion() || to.width === 0 || typeof shot.clone.animate !== "function") {
    shot.clone.remove();
    return Promise.resolve();
  }
  target.style.visibility = "hidden";
  document.body.appendChild(shot.clone);
  const scale = to.width / shot.rect.width;
  const animation = shot.clone.animate(
    [
      { transform: "none" },
      { transform: `translate(${to.left - shot.rect.left}px, ${to.top - shot.rect.top}px) scale(${scale})` },
    ],
    { duration: spring.ms, easing: spring.easing, fill: "forwards" },
  );
  return new Promise((resolve) => {
    const land = () => {
      target.style.visibility = "";
      shot.clone.remove();
      resolve();
    };
    animation.onfinish = land;
    animation.oncancel = land;
  });
}

/* --- across a route change ----------------------------------------------------------------- */

/** How long a handed-off clone waits for the next screen before it goes on its own. */
const HAND_OFF_MS = 1500;
let pending: { shot: Snapshot; timer: number } | null = null;

function dropHandOff(): void {
  if (!pending) return;
  window.clearTimeout(pending.timer);
  pending.shot.clone.remove();
  pending = null;
}

/**
 * Leaves `shot` on screen where it is, over everything, while the route changes under it; the
 * next screen takes it with `takeHandOff` and flies it on. One at a time; unclaimed, it goes.
 */
export function handOff(shot: Snapshot): void {
  dropHandOff();
  document.body.appendChild(shot.clone);
  pending = { shot, timer: window.setTimeout(dropHandOff, HAND_OFF_MS) };
}

/** The clone a previous screen left on screen, if any: the caller now owns it. */
export function takeHandOff(): Snapshot | null {
  if (!pending) return null;
  window.clearTimeout(pending.timer);
  const { shot } = pending;
  pending = null;
  return shot;
}
