import { pendingClientId } from "./retry";

/*
 * Selftest for the id a failed voice note is sent again under. The server takes a message once
 * per client id, so a retry under the first attempt's id cannot land twice when the first
 * attempt did reach the server and only its answer was lost.
 */

function check(cond: boolean, msg: string): void {
  if (!cond) throw new Error(`voice retry selftest: ${msg}`);
}

const id = "3f2b6c1e-8a4d-4c7b-9e21-0a5d7c9b1e44";
check(pendingClientId(`pending:${id}`) === id, "an unsent bubble's id carries its client id");
check(pendingClientId(`pending:${id.toUpperCase()}`) === id, "in lower case, as the server compares it");
check(pendingClientId(id) === null, "a bubble the server already named has none");
check(pendingClientId("pending:") === null, "an empty id is none");
check(pendingClientId("pending:not-a-uuid") === null, "something that is not a UUID is none");

console.log("voice retry selftest: ok");
