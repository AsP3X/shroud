import type { ChatMessage } from "../messaging";
import { parseTextPayload, textPayload } from "../reply";
import { envelopeExtras, fromServer, noteData, stripLegacyTodo, withNoteData } from "./codec";

function check(ok: boolean, what: string): void {
  if (!ok) throw new Error(`codec selftest failed: ${what}`);
}

check(stripLegacyTodo("[todo:0]Buy milk") === "Buy milk", "open marker");
check(stripLegacyTodo("[todo:1]Done") === "Done", "done marker");
check(stripLegacyTodo("[todo:2]x") === "[todo:2]x", "unknown marker kept");
check(stripLegacyTodo("Buy [todo:0]") === "Buy [todo:0]", "marker mid-text kept");

const base: ChatMessage = {
  id: "m1", senderUserId: "u", text: "[todo:1]x", createdAt: "2026-12-13T00:00:00Z",
  isMine: true, deleted: false, failed: false, kind: "text",
};
const out = fromServer(base);
check(out.text === "x" && out.kind === "text", "fromServer strips text marker");
const image: ChatMessage = { ...base, kind: "image", text: "[todo:0]Photo" };
check(fromServer(image) === image, "non-text unchanged");

const n = noteData('{"t":"text","c":"hi","n":{"pin":true}}');
check(n !== null && n.pin === true && Object.keys(n).length === 1, "n object read");
check(noteData('{"t":"text","c":"hi"}') === null, "no n");
check(noteData("plain") === null, "plain text");
check(parseTextPayload('{"t":"text","c":"hi","n":{"x":1}}').text === "hi", "unknown n ignored by parseTextPayload");

// Decode hook: note data in "n" is attached; a message without it is unchanged.
const withN = withNoteData(base, '{"t":"text","c":"hi","n":{"x":1}}');
check(withN.note != null && withN.note.x === 1, "the decode hook attaches n");
check(withNoteData(base, '{"t":"text","c":"hi"}') === base, "no n: unchanged");
check(withNoteData(base, "plain") === base, "plain text: unchanged");

// Encode hook: v1 adds nothing, so a note's wire is the ordinary text envelope.
check(envelopeExtras() === null, "v1 sends no n");
check(envelopeExtras({}) === null, "empty note data sends no n");
const extras = envelopeExtras({ x: 1 });
check(extras != null && (extras.n as { x: number }).x === 1, "note data is sealed under n");
const v1Wire = textPayload("hi", null, null, "me-id", envelopeExtras());
check(!("n" in (JSON.parse(v1Wire) as Record<string, unknown>)), "v1 wire has no n");
const futureWire = textPayload("hi", null, null, "me-id", envelopeExtras({ x: 1 }));
const futureEnvelope = JSON.parse(futureWire) as Record<string, unknown>;
check(futureEnvelope.t === "text" && futureEnvelope.c === "hi" && (futureEnvelope.n as { x: number }).x === 1, "extras land in the envelope");
check(textPayload("hi", null, null, null, { t: "evil", c: "x" }).includes('"c":"hi"'), "extras never override the body");
// A reader without the hook still shows the body of a note that carries "n".
check(parseTextPayload(futureWire).text === "hi", "a reader without the hook reads the body");
