import type { ChatMessage } from "../messaging";
import { parseTextPayload } from "../reply";
import { fromServer, noteData, stripLegacyTodo } from "./codec";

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
