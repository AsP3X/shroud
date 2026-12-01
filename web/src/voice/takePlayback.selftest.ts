/**
 * Which voice note plays after one that reached its end (docs/voice-takes.md, "Playback").
 * Run: `npm test -- takePlayback`.
 */
import { parseMediaPayload, payloadTake, type TakeRef } from "../crypto/mediaPayload";
import { noteAfter, type TakeNote } from "./takePlayback";

function check(cond: boolean, message: string): void {
  if (!cond) throw new Error(`takePlayback selftest: ${message}`);
}

const ALICE = "a11ce000-0000-4000-8000-000000000001";
const BOB = "b0b00000-0000-4000-8000-000000000002";
const TAKE = "0b0e1c1a-5d0c-4c1e-9a53-0d6f2f8f6f11";
const OTHER = "7f1d2c3b-4a59-4e6f-8a7b-9c0d1e2f3a4b";

function voice(id: string, sender: string, take: TakeRef | null): TakeNote {
  return { id, senderUserId: sender, kind: "voice", deleted: false, voiceTake: take };
}
const part = (id: string, n: number, count: number): TakeRef => ({ id, part: n, count });
const text = (id: string, sender: string): TakeNote => ({ id, senderUserId: sender, kind: "text", deleted: false });

// One chat: a three-note take from Alice, with other messages between and around its notes.
const chat: TakeNote[] = [
  voice("plain-before", ALICE, null),
  voice("a1", ALICE, part(TAKE, 1, 3)),
  text("bob-text", BOB),
  voice("a2", ALICE, part(TAKE, 2, 3)),
  voice("bob-plain", BOB, null),
  voice("a3", ALICE, part(TAKE, 3, 3)),
  voice("plain-after", ALICE, null),
  voice("o1", ALICE, part(OTHER, 1, 2)),
  voice("o2", ALICE, part(OTHER, 2, 2)),
];

// Within a take, each note is followed by the next.
check(noteAfter("a1", chat)?.id === "a2", "the first note is followed by the second");
check(noteAfter("a2", chat)?.id === "a3", "the second by the third");
// After the last note it stops, whatever comes next in the chat.
check(noteAfter("a3", chat) === null, "the last note of a take is followed by nothing");
check(noteAfter("o2", chat) === null, "nor is the last note in the chat");
// An ordinary note is never followed, and a take never runs on into another.
check(noteAfter("plain-before", chat) === null, "an ordinary note before a take stops");
check(noteAfter("plain-after", chat) === null, "an ordinary note before another take stops");
check(noteAfter("bob-plain", chat) === null, "an ordinary note between a take's notes stops");
check(noteAfter("o1", chat)?.id === "o2", "the other take plays as its own");
check(noteAfter("bob-text", chat) === null, "a text message is no note");
check(noteAfter("gone", chat) === null, "a note that is no longer in the chat is followed by nothing");
check(noteAfter("a1", []) === null, "an empty chat");

// The next note is missing: playback stops instead of skipping ahead.
const gap = chat.filter((m) => m.id !== "a2");
check(noteAfter("a1", gap) === null, "a missing second note is not skipped");

// The same take id from another sender is another take. A contact who saw the id (the receiver
// of the take) cannot put a note of theirs into the sender's take.
const forged: TakeNote[] = [
  voice("a1", ALICE, part(TAKE, 1, 3)),
  voice("b2", BOB, part(TAKE, 2, 3)),
  voice("a2", ALICE, part(TAKE, 2, 3)),
];
check(noteAfter("a1", forged)?.id === "a2", "another sender's note with the same id is passed over");
check(noteAfter("a1", forged.slice(0, 2)) === null, "and alone it is no continuation");
check(noteAfter("b2", forged) === null, "nor does it lead into the sender's take");
// User ids differ in case between sources; the same user is the same sender.
check(
  noteAfter("a1", [voice("a1", ALICE, part(TAKE, 1, 2)), voice("a2", ALICE.toUpperCase(), part(TAKE, 2, 2))])?.id === "a2",
  "sender ids compare without case",
);

// The id is compared as it is: a trimmed or re-cased copy is another take.
check(
  noteAfter("a1", [voice("a1", ALICE, part(TAKE, 1, 2)), voice("a2", ALICE, part(` ${TAKE}`, 2, 2))]) === null,
  "an id with a space before it is another take",
);
check(
  noteAfter("a1", [voice("a1", ALICE, part(TAKE, 1, 2)), voice("a2", ALICE, part(TAKE.toUpperCase(), 2, 2))]) === null,
  "an id in another case is another take",
);

// Only tp + 1: an earlier note, the same place again and a later place are not next.
const order: TakeNote[] = [
  voice("x3", ALICE, part(TAKE, 3, 3)),
  voice("x1", ALICE, part(TAKE, 1, 3)),
  voice("x1-again", ALICE, part(TAKE, 1, 3)),
];
check(noteAfter("x1", order) === null, "the third does not follow the first");
check(noteAfter("x3", order) === null, "nothing follows the last, earlier notes included");
// It is found wherever it stands in the chat (a retried note lands after later ones).
check(
  noteAfter("y1", [voice("y2", ALICE, part(TAKE, 2, 2)), voice("y1", ALICE, part(TAKE, 1, 2))])?.id === "y2",
  "the next note is found above the finished one too",
);

// Deleted and non-voice messages are not played.
const deleted: TakeNote[] = [
  voice("a1", ALICE, part(TAKE, 1, 2)),
  { ...voice("a2", ALICE, part(TAKE, 2, 2)), deleted: true },
];
check(noteAfter("a1", deleted) === null, "a deleted next note stops playback");
check(
  noteAfter("a1", [voice("a1", ALICE, part(TAKE, 1, 2)), { ...voice("a2", ALICE, part(TAKE, 2, 2)), kind: "image" }]) === null,
  "a photo carrying take fields is no note",
);

// Malformed fields make an ordinary note: it neither continues nor is continued into.
const sealed = (id: string, fields: Record<string, unknown>): TakeNote =>
  voice(
    id,
    ALICE,
    payloadTake(parseMediaPayload(JSON.stringify({ t: "voice", mime: "audio/wav", w: 0, h: 0, k: "a2V5", ...fields }))!),
  );
check(
  noteAfter("m1", [sealed("m1", { tk: TAKE, tp: 1, tn: 2 }), sealed("m2", { tk: TAKE, tp: 2, tn: 2 })])?.id === "m2",
  "well-formed fields continue (the control for the cases below)",
);
for (const [why, first, next] of [
  ["a place past the count on the first", { tk: TAKE, tp: 3, tn: 2 }, { tk: TAKE, tp: 4, tn: 2 }],
  ["a take of one", { tk: TAKE, tp: 1, tn: 1 }, { tk: TAKE, tp: 2, tn: 2 }],
  ["no count on the first", { tk: TAKE, tp: 1 }, { tk: TAKE, tp: 2, tn: 2 }],
  ["an empty id", { tk: "", tp: 1, tn: 2 }, { tk: "", tp: 2, tn: 2 }],
  ["a malformed next note", { tk: TAKE, tp: 1, tn: 2 }, { tk: TAKE, tp: 2, tn: "2" }],
  ["a next note past its count", { tk: TAKE, tp: 1, tn: 2 }, { tk: TAKE, tp: 2, tn: 1 }],
] as const) {
  check(noteAfter("m1", [sealed("m1", first), sealed("m2", next)]) === null, `${why}: playback stops`);
}

console.log("takePlayback selftest ok");
