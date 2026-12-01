/**
 * `parseMediaPayload` keeps the caption (`c`), thumbnail (`th`) and waveform (`wf`) only when the
 * sender sealed them as strings. Anything else is dropped: the bubble code calls `.trim()` on all
 * three, and a contact's modified client must not be able to make a chat's history throw
 * (security audit W1).
 * Run: `npm test -- mediaPayload`.
 */
import { parseMediaPayload, payloadTake, withTake, type MediaPayload } from "./mediaPayload";

function check(condition: boolean, what: string): void {
  if (!condition) throw new Error(`mediaPayload selftest: ${what}`);
}

const base = { t: "image", mime: "image/jpeg", w: 4, h: 3, k: "a2V5" };

const sealed = parseMediaPayload(JSON.stringify({ ...base, c: "caption", th: "qqo=", wf: "AQI=" }));
check(sealed?.c === "caption" && sealed.th === "qqo=" && sealed.wf === "AQI=", "string fields are kept");

for (const odd of [5, {}, [], true, ["x"], { trim: "x" }]) {
  const payload = parseMediaPayload(JSON.stringify({ ...base, c: odd, th: odd, wf: odd }));
  const shown = JSON.stringify(odd);
  check(payload != null, `a payload with ${shown} fields still parses`);
  check(payload!.c === null, `c ${shown} is dropped`);
  check(payload!.th === null, `th ${shown} is dropped`);
  check(payload!.wf === null, `wf ${shown} is dropped`);
}

const absent = parseMediaPayload(JSON.stringify({ ...base, c: null }));
check(absent?.c === null && absent.th === null && absent.wf === null, "null and missing fields stay null");

// ── The take fields of a voice note (docs/voice-takes.md) ────────────────────
// They are the sender's word: kept only when all three are well-formed, else the note is an
// ordinary one.

const voice = { t: "voice", mime: "audio/wav", w: 0, h: 0, k: "a2V5", d: 1000 };
const TK = "0b0e1c1a-5d0c-4c1e-9a53-0d6f2f8f6f11";
const takeOf = (fields: Record<string, unknown>) => {
  const payload = parseMediaPayload(JSON.stringify({ ...voice, ...fields }));
  check(payload != null, `a voice payload with ${JSON.stringify(fields)} still parses`);
  return payloadTake(payload!);
};

const second = takeOf({ tk: TK, tp: 2, tn: 3 });
check(second?.id === TK && second.part === 2 && second.count === 3, "well-formed take fields are kept");
check(takeOf({ tk: TK, tp: 1, tn: 2 })?.part === 1, "the first of two");
check(takeOf({ tk: TK, tp: 2, tn: 2 })?.part === 2, "the last note of a take");
check(takeOf({ tk: "x", tp: 1000, tn: 1000 })?.count === 1000, "up to 1000 notes, any non-empty id");
check(takeOf({ tk: "k".repeat(64), tp: 1, tn: 2 }) !== null, "an id of 64 characters");

// A whole number is one however it is written; the fields are read from the JSON as sent.
const written = parseMediaPayload(`{"t":"voice","mime":"audio/wav","w":0,"h":0,"k":"a2V5","tk":"${TK}","tp":2.0,"tn":3.0}`);
check(payloadTake(written!)?.part === 2 && payloadTake(written!)?.count === 3, "2.0 is the whole number 2");
// The id is compared as it is: not trimmed, not lower-cased.
check(takeOf({ tk: ` ${TK} `, tp: 1, tn: 2 })?.id === ` ${TK} `, "an id keeps its spaces");
check(takeOf({ tk: TK.toUpperCase(), tp: 1, tn: 2 })?.id === TK.toUpperCase(), "and its case");
check(takeOf({ tk: " ", tp: 1, tn: 2 })?.id === " ", "a space is a non-empty id");

check(takeOf({}) === null, "an ordinary note has none");
for (const [why, fields] of [
  ["no id", { tp: 1, tn: 2 }],
  ["no place", { tk: TK, tn: 2 }],
  ["no count", { tk: TK, tp: 1 }],
  ["an empty id", { tk: "", tp: 1, tn: 2 }],
  ["an id of 65 characters", { tk: "k".repeat(65), tp: 1, tn: 2 }],
  ["an id that is not a string", { tk: 7, tp: 1, tn: 2 }],
  ["a take of one", { tk: TK, tp: 1, tn: 1 }],
  ["a take of 1001", { tk: TK, tp: 1, tn: 1001 }],
  ["place 0", { tk: TK, tp: 0, tn: 2 }],
  ["a place past the count", { tk: TK, tp: 3, tn: 2 }],
  ["a negative place", { tk: TK, tp: -1, tn: 2 }],
  ["a fractional place", { tk: TK, tp: 1.5, tn: 2 }],
  ["a fractional count", { tk: TK, tp: 1, tn: 2.5 }],
  ["numbers as strings", { tk: TK, tp: "1", tn: "2" }],
  ["a place as a string", { tk: TK, tp: "1", tn: 2 }],
  ["a count as a string", { tk: TK, tp: 1, tn: "2" }],
  ["a boolean place", { tk: TK, tp: true, tn: 2 }],
  ["a boolean count", { tk: TK, tp: 1, tn: true }],
  ["an id in a list", { tk: [TK], tp: 1, tn: 2 }],
  ["a boolean id", { tk: true, tp: 1, tn: 2 }],
  ["a place in a list", { tk: TK, tp: [1], tn: 2 }],
  ["null fields", { tk: null, tp: null, tn: null }],
] as const) {
  const payload = parseMediaPayload(JSON.stringify({ ...voice, ...fields }))!;
  check(payloadTake(payload) === null, `${why}: an ordinary note`);
  check(payload.tk == null && payload.tp == null && payload.tn == null, `${why}: none of the three is kept`);
}

// Sealing: a note of a take carries all three, an ordinary note none.
const plain: MediaPayload = { ...voice };
check(withTake(plain, null) === plain, "an ordinary note is sealed unchanged");
const sealedTake = withTake(plain, { id: TK, part: 2, count: 3 });
check(sealedTake.tk === TK && sealedTake.tp === 2 && sealedTake.tn === 3, "the three fields are written");
check(!("tk" in plain), "and the payload given is left alone");
const reread = payloadTake(parseMediaPayload(JSON.stringify(sealedTake))!);
check(reread?.id === TK && reread.part === 2 && reread.count === 3, "what is sealed reads back");
// A reader that does not know the fields sees the note it always saw.
const older = JSON.parse(JSON.stringify(sealedTake)) as Record<string, unknown>;
check(older.t === "voice" && older.k === "a2V5" && older.d === 1000, "the other fields are untouched");

console.log("mediaPayload selftest ok");
