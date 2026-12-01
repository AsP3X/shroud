/**
 * The send morph's curves: the spring settles without a visible bounce, each window opens and
 * closes where the mock says, the copy's box runs from the field to the bubble with its right
 * edge on the straight line between them, and a sampled curve turns into well-formed keyframes.
 * Run: npm test -- sendMorph
 */
import {
  boxAt,
  COLOUR_WINDOW,
  colourAt,
  cornersAt,
  cornersCss,
  cubicBezier,
  easeOut,
  liftAt,
  META_WINDOW,
  metaAt,
  placeholderAt,
  remainingAt,
  SAMPLE_COUNT,
  sampled,
  sampleTimes,
  SEND_MORPH_DAMPING,
  SEND_MORPH_LIFT_PX,
  shapeAt,
  smooth,
  spring,
  window01,
} from "./sendMorph";

function check(ok: boolean, what: string): void {
  if (!ok) throw new Error(`send morph selftest: ${what}`);
}

function near(a: number, b: number, eps = 1e-6): boolean {
  return Math.abs(a - b) <= eps;
}

// ---- spring ------------------------------------------------------------------------------------
check(spring(0) === 0, "spring starts at 0");
check(spring(1) === 1, "spring ends at exactly 1");
check(spring(-0.5) === 0 && spring(2) === 1, "spring clamps outside 0..1");
{
  let max = 0;
  let prev = 0;
  let risingUntil = 0;
  for (let i = 1; i <= 1000; i++) {
    const t = i / 1000;
    const s = spring(t);
    if (s > max) max = s;
    if (s >= prev && risingUntil === (i - 1) / 1000) risingUntil = t;
    prev = s;
  }
  check(max > 1, "ζ = 0.84 overshoots a little (underdamped)");
  check(max < 1.012, `overshoot stays under 1.2%, was ${((max - 1) * 100).toFixed(2)}%`);
  check(risingUntil > 0.3, `the spring rises monotonically through its first stretch (until ${risingUntil})`);
  check(spring(0.5) > 0.9, `half-way through it has done most of the travel: ${spring(0.5)}`);
  for (let i = 750; i <= 1000; i++) {
    check(Math.abs(spring(i / 1000) - 1) < 0.01, `settled within 1% from t = 0.75 on (t = ${i / 1000})`);
  }
}
{
  // Critically damped and stiffer: never above 1.
  for (let i = 0; i <= 100; i++) check(spring(i / 100, 1) <= 1 + 1e-9, "critical damping never overshoots");
  check(near(spring(1, 1), 1) && spring(0.5, 1) > 0.8, "critical damping still arrives");
  // The floor on the damping keeps a silly value from exploding.
  for (let i = 0; i <= 100; i++) check(Number.isFinite(spring(i / 100, 0)), "damping floor keeps the curve finite");
}
check(near(remainingAt(0), 1) && near(remainingAt(1), 0), "remaining travel is the spring's complement");
check(near(remainingAt(0.3), 1 - spring(0.3, SEND_MORPH_DAMPING)), "remaining travel uses the default damping");

// ---- windows -----------------------------------------------------------------------------------
check(window01(0, [0.2, 0.4]) === 0 && near(window01(0.3, [0.2, 0.4]), 0.5) && window01(1, [0.2, 0.4]) === 1, "window01");
check(smooth(0) === 0 && smooth(1) === 1 && smooth(0.5) === 0.5 && smooth(0.25) < 0.25, "smoothstep");
check(colourAt(COLOUR_WINDOW[0]) === 0 && colourAt(COLOUR_WINDOW[1]) === 1, "colour window opens at 18% and is done at 48%");
check(colourAt(0.1) === 0 && colourAt(0.33) > 0.4 && colourAt(0.33) < 0.6 && colourAt(0.6) === 1, "colour mid-point");
check(metaAt(META_WINDOW[0]) === 0 && metaAt(META_WINDOW[1]) === 1, "meta window opens at 55% and is done at 80%");
check(metaAt(0.5) === 0 && metaAt(0.9) === 1, "no time or ticks before 55%, in place after 80%");
check(shapeAt(0) === 0 && near(shapeAt(0.7), 1) && shapeAt(1) === 1, "shape eases through 0..70%");
check(shapeAt(0.2) > window01(0.2, [0, 0.7]), "shape leads the straight line (ease-out)");
check(placeholderAt(0.25) === 0 && placeholderAt(0.55) === 1, "placeholder window");

// ---- ease-out bezier ---------------------------------------------------------------------------
check(easeOut(0) === 0 && easeOut(1) === 1, "ease-out ends");
check(easeOut(0.5) > 0.9, `cubic-bezier(0.16, 1, 0.3, 1) has done 90% by half-way: ${easeOut(0.5)}`);
{
  let prev = 0;
  for (let i = 1; i <= 100; i++) {
    const y = easeOut(i / 100);
    check(y >= prev - 1e-9, "ease-out is monotone");
    prev = y;
  }
  const linear = cubicBezier(0, 0, 1, 1);
  check(near(linear(0.25), 0.25, 1e-4) && near(linear(0.8), 0.8, 1e-4), "a linear bezier is the identity");
}

// ---- lift and box ------------------------------------------------------------------------------
check(liftAt(0) === 0 && near(liftAt(1), 0), "lift is zero at both ends");
check(near(liftAt(0.5), -SEND_MORPH_LIFT_PX), "lift peaks at the default 10 px, upward");
check(near(liftAt(1.2), 0), "lift clamps the spring's overshoot");
check(liftAt(0.5, 0) === 0, "lift can be switched off");
{
  const from = { x: 60, y: 600, w: 300, h: 40 };
  const to = { x: 200, y: 500, w: 160, h: 35 };
  const start = boxAt(from, to, 0);
  const end = boxAt(from, to, 1);
  check(start.x === from.x && start.y === from.y && start.w === from.w && start.h === from.h, "box starts as the field");
  check(end.x === to.x && near(end.y, to.y) && end.w === to.w && end.h === to.h, "box ends as the bubble");
  const mid = boxAt(from, to, 0.5, 0);
  check(near(mid.x + mid.w, (from.x + from.w + to.x + to.w) / 2), "right edge sits on the straight line between the right edges");
  check(near(mid.w, 230) && near(mid.h, 37.5), "width and height lerp");
  const lifted = boxAt(from, to, 0.5);
  check(near(lifted.y, mid.y - SEND_MORPH_LIFT_PX), "the lift bows the path upward");
  const tiny = boxAt(from, { x: 0, y: 0, w: 0, h: 0 }, 1);
  check(tiny.w === 1 && tiny.h === 1, "the box never collapses to nothing");
  const over = boxAt(from, to, 1.008);
  check(over.x === to.x && near(over.y, to.y) && over.w === to.w && over.h === to.h, "the spring's overshoot never shrinks the box past the bubble");
  const under = boxAt(from, to, -0.2);
  check(under.w === from.w && under.x === from.x, "nor stretches it before the field");
  // Past the spring's first crossing of 1 (about 64% in), the box is the bubble's, so the last
  // stretch of the flight and the hand-off show one and the same box.
  for (let i = 650; i <= 1000; i++) {
    const late = boxAt(from, to, spring(i / 1000));
    check(late.w === to.w && late.h === to.h, `box settled at t = ${i / 1000}`);
  }
}

// ---- corners -----------------------------------------------------------------------------------
{
  const field = [12, 12, 12, 12] as const;
  const bubble = [16, 16, 8, 16] as const;
  check(cornersAt(field, bubble, 0).join() === "12,12,12,12", "corners start as the field's");
  check(cornersAt(field, bubble, 1).join() === "16,16,8,16", "corners end as the bubble's");
  check(cornersAt(field, bubble, 0.5).join() === "14,14,10,14", "corners lerp per corner");
  check(cornersCss(cornersAt(field, bubble, 0.5)) === "14.00px 14.00px 10.00px 14.00px", "corners as CSS");
}

// ---- sampling ----------------------------------------------------------------------------------
{
  const times = sampleTimes(4);
  check(times.join() === "0,0.25,0.5,0.75,1", "sample times are inclusive and even");
  check(sampleTimes().length === SAMPLE_COUNT + 1, "default sample count");
  const frames = sampled((t) => ({ opacity: colourAt(t), width: `${t * 100}px` }), 10);
  check(frames.length === 11, "one keyframe per sample");
  check(frames[0].offset === 0 && frames[10].offset === 1, "offsets run 0..1");
  for (let i = 1; i < frames.length; i++) check(frames[i].offset > frames[i - 1].offset, "offsets strictly increase");
  check(frames[0].opacity === 0 && frames[10].opacity === 1 && frames[5].width === "50px", "values come from the curve");
}

console.log("send morph selftest ok");
