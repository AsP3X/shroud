import { sessionUserId } from "../accountStorage";

/*
 * Who is signed in, for the service worker (docs/web-account-storage-plan.md step 8, D6). A
 * worker cannot read localStorage, so the page mirrors `shroud.session`'s user into Cache
 * Storage. A push for any other account kept in this browser — or for anyone while nobody is
 * signed in — shows a neutral line instead of its sender (`public/sw.js`).
 *
 * The entry holds a user id and nothing else: it says no more than `shroud.session` already
 * does in the clear. The wipe of the last account deletes it with every other cache.
 */

/** Must match `public/sw.js`. */
export const WORKER_STATE_CACHE = "shroud.worker-state";
const SIGNED_IN_URL = "/signed-in";

/** One write at a time, each reading the session when it runs: the last one always wins. */
let queue: Promise<void> = Promise.resolve();

/** Mirrors who is signed in now: call after anything that changes `shroud.session`. */
export function mirrorSignedIn(): Promise<void> {
  queue = queue.then(writeSignedIn, writeSignedIn);
  return queue;
}

async function writeSignedIn(): Promise<void> {
  if (typeof caches === "undefined") return;
  try {
    const userId = sessionUserId();
    if (userId) {
      await (await caches.open(WORKER_STATE_CACHE)).put(SIGNED_IN_URL, new Response(userId));
      return;
    }
    // Opening would create the cache, and a wipe's final check would find it left behind.
    if (await caches.has(WORKER_STATE_CACHE)) await caches.delete(WORKER_STATE_CACHE);
  } catch {
    /* no Cache Storage: the worker shows every account's pushes as neutral, the safe side */
  }
}
