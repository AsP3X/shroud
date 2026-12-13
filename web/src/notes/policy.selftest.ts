import { NOTES_KEY } from "./identity";
import { NOTES_POLICY, PEER_POLICY, policyFor } from "./policy";

function check(ok: boolean, what: string): void {
  if (!ok) throw new Error(`policy selftest failed: ${what}`);
}

const notes = policyFor(NOTES_KEY);
check(JSON.stringify(notes) === JSON.stringify(NOTES_POLICY), "notes policy");
check(Object.keys(notes).length === 9, "nine fields");
check(Object.values(notes).every((v) => v === false), "every notes field false");
const peer = policyFor("3f2504e0-4f89-41d3-9a0c-0305e82c3301");
check(JSON.stringify(peer) === JSON.stringify(PEER_POLICY), "peer policy");
check(Object.values(peer).every((v) => v === true), "every peer field true");
