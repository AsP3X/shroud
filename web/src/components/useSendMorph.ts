import { useCallback, useEffect, useLayoutEffect, useRef, type RefObject } from "react";
import type { ChatMessage } from "../messaging";
import {
  boxAt,
  COLOUR_WINDOW,
  cornersAt,
  cornersCss,
  lerp,
  META_WINDOW,
  PLACEHOLDER_WINDOW,
  remainingAt,
  sampled,
  SEND_MORPH_DURATION_MS,
  shapeAt,
  spring,
  type Corners,
  type MorphBox,
} from "../sendMorph";

/**
 * The send morph: a plain text send does not vanish from the field and pop up in the thread.
 * A copy of the field, carrying the draft, lifts off and travels to the slot the new bubble
 * takes; on the way its frame, corners, surface and stroke turn into the bubble's, and the time
 * and ticks arrive while the text makes room for them. The real field empties at once and its
 * box shrinks to one line on the same spring, and the thread shifts up to make room. The real
 * row is laid out hidden underneath and takes over in a single frame once the copy has settled
 * on it. Curves and numbers: `sendMorph.ts`; tuned in docs/design/motion/send-morph-mock.html.
 *
 * Built as FLIP: `arm` measures the field at send time; the first render that shows the sent
 * message (the newest own text equal to the draft) renders its row with `morph-landing`
 * (hidden, no entrance animation); the layout effect measures that row at rest, after the
 * thread's own scroll to the bottom, and starts the WAAPI animations. The optimistic message may
 * be swapped for the server's copy in flight (a new id, a new element): the flight is bound to
 * the message by content, re-adopts the new element and keeps it hidden. Replies, link previews
 * and media keep today's entrance; so does everything under prefers-reduced-motion.
 */

type Flight = {
  text: string;
  /** The newest own message before this send: an older copy of the same text never claims it. */
  excludeId: string | null;
  phase: "armed" | "flying";
  /** The field's box, corners, padding, line height and colours at the moment of sending. */
  from: DOMRect;
  fieldHeight: number;
  corners: Corners;
  padding: [number, number, number, number];
  lineHeight: number;
  surface: string;
  stroke: string;
  /** The thread's last element and where it sat, to tell how far the thread shifts up. */
  probe: Element | null;
  probeTop: number | null;
  /** Dropped when no row claims the flight in time (the send was refused before it started). */
  timer: number;
  /** Set once flying. */
  messageId: string | null;
  clone: HTMLElement | null;
  cloneMeta: HTMLElement | null;
  animations: Animation[];
  lead: Animation | null;
  leadFrames: ((target: MorphBox) => Keyframe[]) | null;
  /** Where the copy lands, in the root's coordinates, and what it was measured against. */
  to: MorphBox | null;
  rootBox: DOMRect | null;
  fieldDelta: number;
  metaWidth: number;
  metaOpacity: string;
  metaFrames: ((width: number, opacity: string) => Keyframe[]) | null;
  metaAnimation: Animation | null;
  targetBackground: string;
  targetOpacity: string;
  colourFrames: ((background: string, opacity: string) => Keyframe[]) | null;
  colourAnimation: Animation | null;
};

export type SendMorphRowState = "landing" | "landed" | null;

const TIMING: KeyframeAnimationOptions = { duration: SEND_MORPH_DURATION_MS, easing: "linear", fill: "both" };
/** Close to a smoothstep, for the windows that fade colour and meta in. */
const SMOOTH = "cubic-bezier(0.4, 0, 0.6, 1)";
/** How long an armed flight waits for its row before giving up. */
const CLAIM_MS = 600;

/** The newest own message, when it is the plain text this flight carries. */
function findTarget(messages: ChatMessage[], text: string, excludeId: string | null): string | null {
  for (let i = messages.length - 1; i >= 0; i--) {
    const m = messages[i];
    if (!m.isMine) continue;
    if (m.id === excludeId || m.kind !== "text" || m.deleted || m.replyTo || m.linkPreview) return null;
    return m.text === text ? m.id : null;
  }
  return null;
}

function radii(cs: CSSStyleDeclaration): Corners {
  return [
    parseFloat(cs.borderTopLeftRadius) || 0,
    parseFloat(cs.borderTopRightRadius) || 0,
    parseFloat(cs.borderBottomRightRadius) || 0,
    parseFloat(cs.borderBottomLeftRadius) || 0,
  ];
}

function pads(cs: CSSStyleDeclaration): [number, number, number, number] {
  return [
    parseFloat(cs.paddingTop) || 0,
    parseFloat(cs.paddingRight) || 0,
    parseFloat(cs.paddingBottom) || 0,
    parseFloat(cs.paddingLeft) || 0,
  ];
}

function reducedMotion(): boolean {
  return typeof window.matchMedia === "function" && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
}

export function useSendMorph({
  scroller,
  root,
  grow,
  field,
  messages,
  peerId,
}: {
  /** The `.messages` scroller; its first child is the row list. */
  scroller: RefObject<HTMLDivElement | null>;
  /** The `.thread` section, the copy's stacking context. */
  root: RefObject<HTMLElement | null>;
  /** The `.compose-grow` box the copy starts from. */
  grow: RefObject<HTMLDivElement | null>;
  field: RefObject<HTMLTextAreaElement | null>;
  messages: ChatMessage[];
  peerId: string;
}) {
  const flight = useRef<Flight | null>(null);
  /** Rows that landed from a flight keep their entrance animation off: turning it back on would replay it. */
  const landed = useRef(new Set<string>());
  /** The last flight that landed: the server's copy of its message takes over without fading in again. */
  const lastLanded = useRef<{ text: string; excludeId: string | null } | null>(null);

  const live = flight.current;
  const targetId = live ? findTarget(messages, live.text, live.excludeId) : null;
  const settledId = !live && lastLanded.current ? findTarget(messages, lastLanded.current.text, lastLanded.current.excludeId) : null;

  const rowState = (message: ChatMessage): SendMorphRowState => {
    if (targetId && message.id === targetId) return "landing";
    if (message.id === settledId || landed.current.has(message.id)) return "landed";
    return null;
  };

  const land = useCallback(
    (f: Flight) => {
      window.clearTimeout(f.timer);
      // One task, one frame: the copy goes and the real row shows. Never a cross-fade.
      for (const animation of f.animations) animation.cancel();
      f.clone?.remove();
      scroller.current?.querySelectorAll(".msg-row.morph-landing").forEach((row) => {
        row.classList.remove("morph-landing");
        row.classList.add("morph-landed");
      });
      if (f.messageId) landed.current.add(f.messageId);
      if (f.phase === "flying") lastLanded.current = { text: f.text, excludeId: f.excludeId };
      if (flight.current === f) flight.current = null;
    },
    [scroller],
  );

  /** Measures the field and remembers what the thread looked like; the row claims it on render. */
  const arm = useCallback(
    (draft: string) => {
      const text = draft.trim();
      const growNode = grow.current;
      const area = field.current;
      const node = scroller.current;
      if (!text || !growNode || !area || !node || typeof growNode.animate !== "function") return;
      if (reducedMotion()) return;
      // The field scrolls: not all of its text is on screen, so nothing could lift off whole.
      if (area.scrollHeight > area.clientHeight + 1) return;
      if (flight.current) land(flight.current);
      const gcs = getComputedStyle(growNode);
      const acs = getComputedStyle(area);
      const probe = node.firstElementChild?.lastElementChild ?? null;
      let excludeId: string | null = null;
      for (let i = messages.length - 1; i >= 0; i--) {
        if (messages[i].isMine) {
          excludeId = messages[i].id;
          break;
        }
      }
      const f: Flight = {
        text,
        excludeId,
        phase: "armed",
        from: growNode.getBoundingClientRect(),
        fieldHeight: growNode.getBoundingClientRect().height,
        corners: radii(gcs),
        // The copy has no border: the field's text sits inside its padding and its 1 px stroke.
        padding: [
          (parseFloat(acs.paddingTop) || 0) + (parseFloat(gcs.borderTopWidth) || 0),
          (parseFloat(acs.paddingRight) || 0) + (parseFloat(gcs.borderRightWidth) || 0),
          (parseFloat(acs.paddingBottom) || 0) + (parseFloat(gcs.borderBottomWidth) || 0),
          (parseFloat(acs.paddingLeft) || 0) + (parseFloat(gcs.borderLeftWidth) || 0),
        ],
        lineHeight: parseFloat(acs.lineHeight) || parseFloat(acs.fontSize) * 1.35,
        surface: gcs.backgroundColor,
        stroke: gcs.borderTopColor,
        probe,
        probeTop: probe?.getBoundingClientRect().top ?? null,
        timer: window.setTimeout(() => {
          if (flight.current?.phase === "armed") flight.current = null;
        }, CLAIM_MS),
        messageId: null,
        clone: null,
        cloneMeta: null,
        animations: [],
        lead: null,
        leadFrames: null,
        to: null,
        rootBox: null,
        fieldDelta: 0,
        metaWidth: 0,
        metaOpacity: "1",
        metaFrames: null,
        metaAnimation: null,
        targetBackground: "",
        targetOpacity: "",
        colourFrames: null,
        colourAnimation: null,
      };
      flight.current = f;
    },
    [grow, field, scroller, messages, land],
  );

  /** "auto" while a flight waits for its row: the copy aims at the row's resting place. */
  const sendScroll = (): ScrollBehavior | null => (flight.current?.phase === "armed" ? "auto" : null);

  function launch(f: Flight, row: HTMLElement, id: string) {
    const rootNode = root.current;
    const growNode = grow.current;
    const area = field.current;
    const node = scroller.current;
    const inner = node?.firstElementChild instanceof HTMLElement ? node.firstElementChild : null;
    const bubble = row.querySelector<HTMLElement>(".bubble");
    const body = bubble?.querySelector<HTMLElement>(".bubble-body") ?? null;
    const text = body?.querySelector<HTMLElement>(".bubble-text") ?? null;
    const meta = body?.querySelector<HTMLElement>(".bubble-meta") ?? null;
    if (!rootNode || !growNode || !area || !node || !inner || !bubble || !body || !text || !meta) {
      // Nothing can fly: let the row in the ordinary way.
      row.classList.remove("morph-landing");
      land(f);
      return;
    }

    // Everything measured here is the resting layout: the draft is cleared, the field is one line
    // and the thread has scrolled to the bottom. The animations below start from the old layout.
    const rootBox = rootNode.getBoundingClientRect();
    const toRect = bubble.getBoundingClientRect();
    const bcs = getComputedStyle(bubble);
    const mcs = getComputedStyle(meta);
    const fieldAfter = growNode.getBoundingClientRect().height;
    const fieldDelta = f.fieldHeight - fieldAfter;
    const probeNow = f.probe?.isConnected ? f.probe.getBoundingClientRect().top : null;
    // How far the rows above moved up: the new row's height and gap, as they stood before the
    // field collapsed (its collapse is animated from the old height below).
    let shift = probeNow !== null && f.probeTop !== null ? f.probeTop - probeNow + fieldDelta : 0;
    if (Math.abs(shift) > node.clientHeight) shift = 0;
    const metaWidth = meta.getBoundingClientRect().width;
    const gap = parseFloat(getComputedStyle(body).columnGap) || 0;
    const from: MorphBox = { x: f.from.left - rootBox.left, y: f.from.top - rootBox.top, w: f.from.width, h: f.from.height };
    const to: MorphBox = { x: toRect.left - rootBox.left, y: toRect.top - rootBox.top, w: toRect.width, h: toRect.height };
    const toCorners = radii(bcs);
    const toPadding = pads(bcs);
    const toLineHeight = parseFloat(bcs.lineHeight) || f.lineHeight;

    // The copy: the bubble's own markup (text, then time and ticks), so the last frame is the
    // real row to the pixel. Its box, corners and colours are the animations' alone.
    const clone = document.createElement("div");
    clone.className = "bubble out send-morph-clone";
    clone.setAttribute("aria-hidden", "true");
    const cloneBody = document.createElement("div");
    cloneBody.className = "bubble-body";
    const cloneMeta = meta.cloneNode(true) as HTMLElement;
    cloneBody.append(text.cloneNode(true), cloneMeta);
    clone.append(cloneBody);
    rootNode.append(clone);

    const leadFrames = (target: MorphBox): Keyframe[] =>
      sampled((t) => {
        const s = spring(t);
        const box = boxAt(from, target, s);
        const shape = shapeAt(t);
        const pad = f.padding.map((p, i) => lerp(p, toPadding[i], shape).toFixed(3) + "px").join(" ");
        return {
          transform: `translate(${box.x.toFixed(3)}px, ${box.y.toFixed(3)}px)`,
          width: `${box.w.toFixed(3)}px`,
          height: `${box.h.toFixed(3)}px`,
          borderRadius: cornersCss(cornersAt(f.corners, toCorners, shape)),
          padding: pad,
          lineHeight: `${lerp(f.lineHeight, toLineHeight, shape).toFixed(3)}px`,
        };
      });
    const lead = clone.animate(leadFrames(to), TIMING);
    const colourFrames = (background: string, opacity: string): Keyframe[] => [
      { offset: 0, backgroundColor: f.surface, boxShadow: `inset 0 0 0 1px ${f.stroke}`, opacity: 1 },
      { offset: COLOUR_WINDOW[0], backgroundColor: f.surface, boxShadow: `inset 0 0 0 1px ${f.stroke}`, opacity: 1, easing: SMOOTH },
      { offset: COLOUR_WINDOW[1], backgroundColor: background, boxShadow: "inset 0 0 0 1px transparent", opacity },
      { offset: 1, backgroundColor: background, boxShadow: "inset 0 0 0 1px transparent", opacity },
    ];
    const colourAnimation = clone.animate(colourFrames(bcs.backgroundColor, bcs.opacity), TIMING);
    // Read now, not when the frames are rebuilt: a computed style goes blank once its element
    // has left the document (the optimistic row does, when the server's copy takes its place).
    const metaOpacity = mcs.opacity || "1";
    const metaFrames = (width: number, opacity: string): Keyframe[] => [
      { offset: 0, width: "0px", opacity: 0, transform: "translateY(4px)" },
      { offset: META_WINDOW[0], width: "0px", opacity: 0, transform: "translateY(4px)", easing: SMOOTH },
      { offset: META_WINDOW[1], width: `${width.toFixed(2)}px`, opacity, transform: "none" },
      { offset: 1, width: `${width.toFixed(2)}px`, opacity, transform: "none" },
    ];
    const metaAnimation = cloneMeta.animate(metaFrames(metaWidth, metaOpacity), TIMING);
    const gapAnimation = cloneBody.animate(
      [
        { offset: 0, columnGap: "0px" },
        { offset: META_WINDOW[0], columnGap: "0px", easing: SMOOTH },
        { offset: META_WINDOW[1], columnGap: `${gap}px` },
        { offset: 1, columnGap: `${gap}px` },
      ],
      TIMING,
    );
    // The emptied field under the copy shows its placeholder and caret once the copy has left.
    const placeholderAnimation = area.animate(
      [
        { offset: 0, opacity: 0 },
        { offset: PLACEHOLDER_WINDOW[0], opacity: 0, easing: SMOOTH },
        { offset: PLACEHOLDER_WINDOW[1], opacity: 1 },
        { offset: 1, opacity: 1 },
      ],
      TIMING,
    );
    const animations = [lead, colourAnimation, metaAnimation, gapAnimation, placeholderAnimation];
    if (fieldDelta > 0.5) {
      animations.push(
        growNode.animate(
          sampled((t) => ({ height: `${lerp(f.fieldHeight, fieldAfter, spring(t)).toFixed(2)}px` })),
          TIMING,
        ),
      );
    }
    if (Math.abs(shift) > 0.5) {
      // The rows above slide up from where they were. Each row on screen moves on its own: a
      // transform on the whole list would reach below the new row and grow the scroll range,
      // and the thread would scroll by that much under the flight. Rows after the new one (a
      // typing bubble) stay put.
      const view = node.getBoundingClientRect();
      const slide = sampled((t) => ({ transform: `translateY(${(shift * remainingAt(t)).toFixed(3)}px)` }));
      for (const child of Array.from(inner.children)) {
        if (child === row) break;
        const box = child.getBoundingClientRect();
        if (box.bottom < view.top - Math.abs(shift) || box.top > view.bottom + Math.abs(shift)) continue;
        animations.push(child.animate(slide, TIMING));
      }
    }
    // The field is tall again for the first frame; keep the thread's bottom pinned to the shorter
    // viewport, as the resize observer will from the next frame on.
    void growNode.getBoundingClientRect();
    node.scrollTop = node.scrollHeight;

    f.phase = "flying";
    f.messageId = id;
    f.clone = clone;
    f.cloneMeta = cloneMeta;
    f.animations = animations;
    f.lead = lead;
    f.leadFrames = leadFrames;
    f.to = to;
    f.rootBox = rootBox;
    f.fieldDelta = fieldDelta;
    f.metaWidth = metaWidth;
    f.metaOpacity = metaOpacity;
    f.metaFrames = metaFrames;
    f.metaAnimation = metaAnimation;
    f.targetBackground = bcs.backgroundColor;
    f.targetOpacity = bcs.opacity;
    f.colourFrames = colourFrames;
    f.colourAnimation = colourAnimation;
    lead.onfinish = () => {
      if (flight.current === f) land(f);
    };
  }

  /** The row changed under a flight (server id, ticks, time): the copy follows, in place. */
  function sync(f: Flight, row: HTMLElement) {
    const bubble = row.querySelector<HTMLElement>(".bubble");
    const meta = bubble?.querySelector<HTMLElement>(".bubble-meta") ?? null;
    if (!bubble || !meta || !f.cloneMeta || !f.lead) return;
    if (meta.innerHTML !== f.cloneMeta.innerHTML) f.cloneMeta.replaceChildren(...Array.from(meta.cloneNode(true).childNodes));
    const elapsed = Number(f.lead.currentTime ?? 0);
    const retime = (old: Animation | null, next: Animation) => {
      old?.cancel();
      next.currentTime = elapsed;
      f.animations = f.animations.filter((a) => a !== old).concat(next);
      return next;
    };
    // The bubble may have changed size (a tick for the clock, a new time): aim the copy at the
    // new box, as it will rest once the field has collapsed under it.
    const rect = bubble.getBoundingClientRect();
    if (f.to && f.rootBox && f.leadFrames && f.clone) {
      const restTop = rect.top + f.fieldDelta * remainingAt(elapsed / SEND_MORPH_DURATION_MS);
      const to: MorphBox = { x: rect.left - f.rootBox.left, y: restTop - f.rootBox.top, w: rect.width, h: rect.height };
      if (Math.abs(to.w - f.to.w) > 0.01 || Math.abs(to.h - f.to.h) > 0.01 || Math.abs(to.x - f.to.x) > 0.01 || Math.abs(to.y - f.to.y) > 0.5) {
        f.to = to;
        f.lead = retime(f.lead, f.clone.animate(f.leadFrames(to), TIMING));
        f.lead.onfinish = () => {
          if (flight.current === f) land(f);
        };
      }
    }
    const width = meta.getBoundingClientRect().width;
    const metaOpacity = getComputedStyle(meta).opacity || f.metaOpacity;
    if ((Math.abs(width - f.metaWidth) > 0.01 || metaOpacity !== f.metaOpacity) && f.metaFrames) {
      f.metaWidth = width;
      f.metaOpacity = metaOpacity;
      f.metaAnimation = retime(f.metaAnimation, f.cloneMeta.animate(f.metaFrames(width, metaOpacity), TIMING));
    }
    const bcs = getComputedStyle(bubble);
    if ((bcs.backgroundColor !== f.targetBackground || bcs.opacity !== f.targetOpacity) && f.colourFrames && f.clone) {
      f.targetBackground = bcs.backgroundColor;
      f.targetOpacity = bcs.opacity;
      f.colourAnimation = retime(f.colourAnimation, f.clone.animate(f.colourFrames(bcs.backgroundColor, bcs.opacity), TIMING));
    }
  }

  useLayoutEffect(() => {
    const f = flight.current;
    const node = scroller.current;
    if (!f) {
      if (settledId) landed.current.add(settledId);
      return;
    }
    if (!targetId) {
      // The row is gone (dropped, deleted, or a newer send took its place): finish now.
      if (f.phase === "flying") land(f);
      return;
    }
    const row = node?.querySelector<HTMLElement>(`.msg-row[data-message-id="${CSS.escape(targetId.toLowerCase())}"]`) ?? null;
    if (!row) return;
    const message = messages.find((m) => m.id === targetId);
    if (message?.failed) {
      // A failed send turns red: that is news, not the morph's to hide.
      land(f);
      return;
    }
    if (f.phase === "armed") launch(f, row, targetId);
    else {
      f.messageId = targetId;
      sync(f, row);
    }
  });

  /* Another chat, or leaving: nothing of the flight survives. */
  useEffect(() => {
    return () => {
      if (flight.current) land(flight.current);
      landed.current.clear();
      lastLanded.current = null;
    };
  }, [peerId, land]);

  return { arm, rowState, sendScroll };
}
