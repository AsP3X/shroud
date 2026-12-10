/**
 * The springs of "Motion — Account switch": they start at 0, overshoot once by a little, and come
 * to rest at exactly 1, in the time the design frame states. Without `linear()` (Node here) the
 * cubic stands in.
 */
import { FLIGHT, SNAP, sampleSpring } from "./spring";

function check(ok: boolean, message: string): void {
  if (!ok) throw new Error(message);
}

for (const [name, k, c, settle, overshoot] of [
  ["snap", 520, 34, 392, 0.014],
  ["flight", 420, 30, 433, 0.019],
] as const) {
  const { points, ms } = sampleSpring(k, c);
  check(points[0] === 0 && points[points.length - 1] === 1, `${name}: from 0 to 1`);
  check(Math.abs(ms - settle) <= 10, `${name}: settles in ${ms} ms (design: ${settle})`);
  const peak = Math.max(...points);
  check(peak > 1 && peak - 1 <= overshoot + 0.005, `${name}: one small overshoot (${(peak - 1).toFixed(3)})`);
  check(points.length <= 42, `${name}: a short linear() (${points.length} points)`);
}
check(SNAP.easing.startsWith("cubic-bezier(") && FLIGHT.ms > 0, "without linear() the cubic stands in");

console.log("spring selftest ok");
