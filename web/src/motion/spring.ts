/*
 * Springs for the Web Animations API (docs/web-account-switching-plan.md §9, design frame
 * "Motion — Account switch"). A damped spring is simulated once and sampled into a CSS `linear()`
 * easing, so a surface overshoots once and settles. Where `linear()` is missing the nearest
 * cubic stands in, as `--roll` does in index.css.
 */

export type Spring = { easing: string; ms: number };

/** The fallback where `linear()` is missing: fast out, no overshoot. */
const FALLBACK_EASE = "cubic-bezier(0.16, 1, 0.3, 1)";

function linearSupported(): boolean {
  try {
    return typeof CSS !== "undefined" && typeof CSS.supports === "function" && CSS.supports("animation-timing-function", "linear(0, 1)");
  } catch {
    return false;
  }
}

/** Samples a spring (mass 1) from 0 to rest into at most ~40 points. Exported for the tests. */
export function sampleSpring(stiffness: number, damping: number): { points: number[]; ms: number } {
  const dt = 1 / 120;
  let x = 0;
  let v = 0;
  let t = 0;
  const raw = [0];
  while (t < 2) {
    v += (-stiffness * (x - 1) - damping * v) * dt;
    x += v * dt;
    t += dt;
    raw.push(x);
    if (Math.abs(x - 1) < 0.001 && Math.abs(v) < 0.01) break;
  }
  const step = Math.max(1, Math.ceil(raw.length / 40));
  const points = raw.filter((_, i) => i % step === 0).map((p) => Math.round(p * 1000) / 1000);
  points.push(1);
  return { points, ms: Math.round(t * 1000) };
}

function spring(stiffness: number, damping: number): Spring {
  const { points, ms } = sampleSpring(stiffness, damping);
  // Without the overshoot the cubic reaches rest sooner than the spring settles.
  return linearSupported() ? { easing: `linear(${points.join(", ")})`, ms } : { easing: FALLBACK_EASE, ms: Math.round(ms * 0.75) };
}

/** Panels growing and shrinking: settles in ~390 ms, overshoot 1.4 %. */
export const SNAP = spring(520, 34);
/** Avatars in flight: settles in ~430 ms, overshoot 1.9 %. */
export const FLIGHT = spring(420, 30);
/** Closing and draining back: no spring. */
export const CLOSE_EASE = "cubic-bezier(0.4, 0, 0.2, 1)";
export const CLOSE_MS = 170;

export function reducedMotion(): boolean {
  try {
    return typeof matchMedia === "function" && matchMedia("(prefers-reduced-motion: reduce)").matches;
  } catch {
    return false;
  }
}
