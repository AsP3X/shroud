const PENDING = "pending:";
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/**
 * The client id an unsent bubble was first sent under: the UUID in its `pending:<uuid>` id, in
 * lower case. Null for a bubble the server already named.
 *
 * A failed voice note is sent again under this id. The server takes a message once per client
 * id, so when the first attempt did arrive and only its answer was lost, the retry is answered
 * with that message and the note does not land twice.
 */
export function pendingClientId(bubbleId: string): string | null {
  if (!bubbleId.startsWith(PENDING)) return null;
  const id = bubbleId.slice(PENDING.length).toLowerCase();
  return UUID.test(id) ? id : null;
}
