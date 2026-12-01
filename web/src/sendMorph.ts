/**
 * The send morph's choreography as pure functions of time, so Thread.tsx only has to measure
 * boxes and hand WAAPI the keyframes. Tuned in `docs/design/motion/send-morph-mock.html`
 * (Web platform mode); the numbers here are that mock's.
 *
 * Progress runs 0 = the composer field, 1 = the outgoing bubble. One spring carries the frame,
 * the thread's shift and the field's collapse; the colour and the meta (time and ticks) follow
 * their own windows of it. CSS has no spring, so `sampled` turns a curve into linear keyframes.
 */

/** One spring from the field to the bubble, settled by the end. */
export const SEND_MORPH_DURATION_MS = 520;
/** Underdamped: a hair of overshoot when the bubble lands, never a visible bounce. */
export const SEND_MORPH_DAMPING = 0.84;
/** Arc above the straight path, so the bubble reads as thrown rather than slid. */
export const SEND_MORPH_LIFT_PX = 10;
/** The field's surface and accent stroke become the bubble's tint through this window. */
export const COLOUR_WINDOW: readonly [number, number] = [0.18, 0.48];
/** Time and ticks fade in and rise into place; the text makes room for them. */
export const META_WINDOW: readonly [number, number] = [0.55, 0.8];
/** Corners and padding ease from the field's to the bubble's through this window. */
export const SHAPE_WINDOW: readonly [number, number] = [0, 0.7];
/** The emptied field's placeholder shows once the copy has left it. */
export const PLACEHOLDER_WINDOW: readonly [number, number] = [0.25, 0.55];
/** How many keyframes a sampled curve gets: one every ~9 ms of the flight. */
export const SAMPLE_COUNT = 60;

/** A box in the clone's coordinate space (left, top, width, height). */
export type MorphBox = { x: number; y: number; w: number; h: number };

/** Four corner radii: top-left, top-right, bottom-right, bottom-left. */
export type Corners = readonly [number, number, number, number];

export function clamp01(value: number): number {
  return value < 0 ? 0 : value > 1 ? 1 : value;
}

export function lerp(a: number, b: number, t: number): number {
  return a + (b - a) * t;
}

/** 0 before the window, 1 after it, linear in between. */
export function window01(t: number, [from, to]: readonly [number, number]): number {
  return clamp01((t - from) / Math.max(to - from, 1e-4));
}

/** Hermite smoothstep. */
export function smooth(p: number): number {
  const t = clamp01(p);
  return t * t * (3 - 2 * t);
}

/** 0 before the window, 1 after it, smoothstepped through it. */
export function eased(t: number, window: readonly [number, number]): number {
  return smooth(window01(t, window));
}

/**
 * Underdamped spring normalised so that it has settled by t = 1 for the given damping ratio
 * (the natural frequency is picked from the damping, ω = 6.2 / ζ, so e^(-ζωt) is ~0.2% at t = 1).
 * Overshoots by about 0.8% at ζ = 0.84; critically damped and above never overshoot.
 */
export function spring(t: number, zeta: number = SEND_MORPH_DAMPING): number {
  if (t <= 0) return 0;
  if (t >= 1) return 1;
  const z = Math.max(zeta, 0.3);
  const omega = 6.2 / z;
  if (z >= 0.999) {
    const e = Math.exp(-omega * t);
    return 1 - e * (1 + omega * t);
  }
  const wd = omega * Math.sqrt(1 - z * z);
  return 1 - Math.exp(-z * omega * t) * (Math.cos(wd * t) + ((z * omega) / wd) * Math.sin(wd * t));
}

/** The client's own `--ease`, cubic-bezier(0.16, 1, 0.3, 1), solved for y at a given x. */
export function easeOut(x: number): number {
  return cubicBezier(0.16, 1, 0.3, 1)(x);
}

export function cubicBezier(x1: number, y1: number, x2: number, y2: number): (x: number) => number {
  const sample = (a: number, b: number, t: number) => {
    const mt = 1 - t;
    return 3 * mt * mt * t * a + 3 * mt * t * t * b + t * t * t;
  };
  return (x) => {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    let lo = 0;
    let hi = 1;
    let t = x;
    for (let i = 0; i < 32; i++) {
      const cx = sample(x1, x2, t);
      if (Math.abs(cx - x) < 1e-5) break;
      if (cx < x) lo = t;
      else hi = t;
      t = (lo + hi) / 2;
    }
    return sample(y1, y2, t);
  };
}

/** 0 = the field's surface and stroke, 1 = the bubble's tint. */
export function colourAt(t: number): number {
  return eased(t, COLOUR_WINDOW);
}

/** 0 = no time or ticks yet, 1 = in place at their natural width. */
export function metaAt(t: number): number {
  return eased(t, META_WINDOW);
}

/** 0 = the field's corners and padding, 1 = the bubble's. */
export function shapeAt(t: number): number {
  return easeOut(window01(t, SHAPE_WINDOW));
}

/** 0 = placeholder still hidden under the copy, 1 = showing. */
export function placeholderAt(t: number): number {
  return eased(t, PLACEHOLDER_WINDOW);
}

/** Vertical offset above the straight path (negative = up); zero at both ends of the spring. */
export function liftAt(s: number, lift: number = SEND_MORPH_LIFT_PX): number {
  return -lift * Math.sin(Math.PI * clamp01(s));
}

/**
 * The copy's box between the field's and the bubble's at spring value `s`, with the right edge
 * on the straight line between the two right edges: the field gathers itself toward the
 * trailing side rather than sliding over as a block. The lift bows it upward on the way.
 *
 * The spring's overshoot is clamped here: past the target the box would be a hair narrower than
 * the bubble, and a text that just fits its line would wrap for the last stretch of the flight
 * and snap back at the hand-off. From the moment the spring reaches 1 the box is the bubble's.
 */
export function boxAt(from: MorphBox, to: MorphBox, s: number, lift: number = SEND_MORPH_LIFT_PX): MorphBox {
  const p = clamp01(s);
  const w = Math.max(lerp(from.w, to.w, p), 1);
  const h = Math.max(lerp(from.h, to.h, p), 1);
  const right = lerp(from.x + from.w, to.x + to.w, p);
  return { x: right - w, y: lerp(from.y, to.y, p) + liftAt(p, lift), w, h };
}

export function cornersAt(from: Corners, to: Corners, shape: number): Corners {
  return [
    lerp(from[0], to[0], shape),
    lerp(from[1], to[1], shape),
    lerp(from[2], to[2], shape),
    lerp(from[3], to[3], shape),
  ];
}

export function cornersCss(c: Corners): string {
  return c.map((r) => `${r.toFixed(2)}px`).join(" ");
}

/** `count + 1` evenly spaced times from 0 to 1 inclusive. */
export function sampleTimes(count: number = SAMPLE_COUNT): number[] {
  const times: number[] = [];
  for (let i = 0; i <= count; i++) times.push(i / count);
  return times;
}

/**
 * Keyframes for WAAPI: one per sample, each carrying its `offset`, played with a linear easing
 * so the browser draws straight lines between the curve's samples.
 */
export function sampled<K extends Record<string, string | number>>(
  frame: (t: number) => K,
  count: number = SAMPLE_COUNT,
): (K & { offset: number })[] {
  return sampleTimes(count).map((t) => ({ ...frame(t), offset: t }));
}

/**
 * The thread shifts up and the field collapses on the flight spring: what's left of a travel
 * at time t, as a fraction of the whole (1 at the start, 0 once settled).
 */
export function remainingAt(t: number, zeta: number = SEND_MORPH_DAMPING): number {
  return 1 - spring(t, zeta);
}
