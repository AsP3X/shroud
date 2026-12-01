import { BodyTooLargeError, readBody } from "./cappedBody";

/*
 * Selftest for the download cap. A contact chooses which blob a media message points at and the
 * server takes blobs up to 2 GiB, so a download must stop at what its kind of message allows
 * instead of filling the tab's memory.
 */

function check(cond: boolean, msg: string): void {
  if (!cond) throw new Error(`cappedBody selftest: ${msg}`);
}

/** A response of `chunks` × `chunkBytes`; counts what was actually pulled from it. */
function streamed(chunks: number, chunkBytes: number, contentLength: boolean) {
  const state = { pulled: 0, cancelled: false };
  let sent = 0;
  const body = new ReadableStream<Uint8Array>(
    {
      pull(controller) {
        if (sent === chunks) {
          controller.close();
          return;
        }
        sent += 1;
        state.pulled += chunkBytes;
        controller.enqueue(new Uint8Array(chunkBytes).fill(sent));
      },
      cancel() {
        state.cancelled = true;
      },
    },
    { highWaterMark: 0 },
  );
  const headers = new Headers();
  if (contentLength) headers.set("Content-Length", String(chunks * chunkBytes));
  return { res: new Response(body, { headers }), state };
}

async function refused(run: Promise<Uint8Array>): Promise<boolean> {
  try {
    await run;
    return false;
  } catch (err) {
    return err instanceof BodyTooLargeError;
  }
}

// Under the cap: every byte, in order, with progress.
{
  const { res } = streamed(4, 1000, true);
  const seen: Array<[number, number | null]> = [];
  const bytes = await readBody(res, { maxBytes: 4000, onProgress: (l, t) => seen.push([l, t]) });
  check(bytes.byteLength === 4000, "a body at the cap is read whole");
  check(bytes[0] === 1 && bytes[3999] === 4, "chunks are joined in order");
  check(seen[0]?.[0] === 0 && seen.at(-1)?.[0] === 4000, "progress runs from 0 to the end");
  check(seen.at(-1)?.[1] === 4000, "progress knows the declared total");
}

// The server says up front that the body is too large: refused before a byte is read.
{
  const { res, state } = streamed(1000, 1000, true);
  check(await refused(readBody(res, { maxBytes: 4000 })), "a declared length over the cap is refused");
  check(state.pulled <= 1000, `nothing is downloaded first (pulled ${state.pulled})`);
}

// No declared length (or a lying one): the read stops once the cap is passed.
{
  const { res, state } = streamed(1000, 1000, false);
  check(await refused(readBody(res, { maxBytes: 4000 })), "an undeclared body over the cap is refused");
  check(state.pulled <= 6000, `the download stops at the cap (pulled ${state.pulled})`);
  check(state.cancelled, "the rest of the body is cancelled");
}

// Without a cap the whole body is read, as before.
{
  const { res } = streamed(10, 1000, false);
  check((await readBody(res)).byteLength === 10_000, "no cap reads everything");
}

// The caller's expected size is the progress total when the server declares none.
{
  const { res } = streamed(2, 1000, false);
  const totals: Array<number | null> = [];
  await readBody(res, { expectedBytes: 2000, onProgress: (_l, t) => totals.push(t) });
  check(totals.every((t) => t === 2000), "the expected size stands in for a missing length");
}

console.log("cappedBody selftest: ok");
