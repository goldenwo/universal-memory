/**
 * server/lib/lost-vectors.mjs — gives entries whose vector is all zeros a vector again.
 *
 * Qdrant 1.13.0, bundled up to v1.32.2, loses vectors when its data is in a Windows folder: it
 * writes them past the end of their place in the file, and from its next start on, or once it has
 * built a search index, it reads zeros. Payloads, counts and filters stay right, so nothing shows
 * but that search does not find those memories: a zero vector scores 0 for every query. Newer
 * versions do not do this, and keep the zeros they are given, the conversion by
 * bin/qdrant-start.sh included.
 *
 * A vector follows from the text and the model, so it is made again from the text in the payload.
 * What the file still holds past the end is no way back: rows without an id, in another order
 * than the entries, old versions of changed ones among them.
 *
 * The server runs this after each start. That also covers a store that was converted by a
 * release that did not have it, and a repair that was cut off: what has a vector is not lost.
 */
import { embedBatchOf, embedMany } from './embed.mjs';
import { getLogger } from './logger.mjs';
import { REFUSED_FOR_ITS_CONTENT } from './provider/errors.mjs';
import { getRealClient } from './qdrant-client-resolver.mjs';
import { withRetry } from './retry.mjs';

// 63 s of waiting in all: providers count their limits per minute.
const RETRY = { maxRetries: 6, baseDelayMs: 1000 };

const isZero = (vector) => vector.every((x) => x === 0);

/** One scan by score, so that no vector has to be loaded: against a random one only zeros give exactly 0. */
async function lostIds(client, collection) {
  const { count } = await client.count(collection, { exact: true });
  if (count === 0) return [];
  const { size } = (await client.getCollection(collection)).config.params.vectors;
  const vector = Array.from({ length: size }, () => Math.random() - 0.5);
  const hits = await client.search(collection, { vector, limit: count, params: { exact: true }, with_payload: false });
  return hits.filter((hit) => hit.score === 0).map((hit) => hit.id);
}

/** `points` in batches with texts of at most `maxBytes` together, or one longer text. */
function batchesOf(points, maxBytes) {
  const batches = [];
  let bytes = 0;
  for (const point of points) {
    const size = Buffer.byteLength(point.payload.data);
    if (batches.length === 0 || bytes + size > maxBytes) {
      batches.push([]);
      bytes = 0;
    }
    batches.at(-1).push(point);
    bytes += size;
  }
  return batches;
}

/** `points` with a new vector each, without those whose text the provider refuses. */
async function withVectors(points, retry) {
  try {
    const { vectors } = await withRetry(() => embedMany(points.map((p) => p.payload.data)), retry);
    return points.map((point, i) => ({ ...point, vector: vectors[i] }));
  } catch (err) {
    if (!REFUSED_FOR_ITS_CONTENT.has(err.cause?.status)) throw err;
    if (points.length === 1) return [];
    const half = Math.ceil(points.length / 2);
    return [...await withVectors(points.slice(0, half), retry), ...await withVectors(points.slice(half), retry)];
  }
}

async function repair(client, collection, ids, retry) {
  const limit = embedBatchOf();
  for (let i = 0; i < ids.length; i += limit.texts) {
    const points = await client.retrieve(collection, { ids: ids.slice(i, i + limit.texts), with_payload: ['data'] });
    for (const batch of batchesOf(points.filter((p) => p.payload?.data && typeof p.payload.data === 'string'), limit.bytes)) {
      const made = await withVectors(batch, retry);
      // That can have taken a minute. An entry written in the meantime has a vector of its own.
      const now = await client.retrieve(collection, { ids: made.map((p) => p.id), with_payload: ['data'], with_vector: true });
      const lost = new Map(now.filter((p) => isZero(p.vector)).map((p) => [p.id, p.payload?.data]));
      const update = made.filter((p) => lost.get(p.id) === p.payload.data).map(({ id, vector }) => ({ id, vector }));
      if (update.length === 0) continue;
      await client.updateVectors(collection, { wait: true, points: update }).catch((err) => {
        if (err.status !== 404) throw err; // one was deleted just now; the others are updated
      });
    }
  }
}

/**
 * Finds what is lost in the collection of `memory` and repairs it. Says so in the log, at the
 * start and at the end, and nothing when nothing is lost. Errors end up there too.
 *
 * @param {object} args
 * @param {object} args.memory - the server's mem0 Memory; only its Qdrant settings are used
 * @param {{ info: Function, warn: Function }} [args.log]
 * @param {{ maxRetries: number, baseDelayMs: number }} [args.retry] - for a provider that is busy or down
 */
export async function restoreLostVectors({ memory, log = getLogger(), retry = RETRY }) {
  let lost = [];
  try {
    const client = await getRealClient(memory);
    const collection = memory.config.vectorStore.config.collectionName;
    lost = await lostIds(client, collection);
    const count = lost.length;
    if (count === 0) return;
    log.warn({ code: 'VECTORS_LOST', count },
      `[mem0-mcp] Search cannot find ${count} memories, because their vectors are lost. An older Qdrant did that to stores in a Windows folder. ` +
      'Making the vectors again from the texts; there is nothing to do for you.');
    await repair(client, collection, lost, retry);
    lost = await lostIds(client, collection);
    if (lost.length === 0) {
      log.info({ code: 'VECTORS_RESTORED', count }, `[mem0-mcp] Done: search finds those ${count} memories again.`);
    } else {
      log.warn({ code: 'VECTORS_STILL_LOST', count: lost.length, ids: lost.slice(0, 100) },
        `[mem0-mcp] Search still cannot find ${lost.length} of them: they have no text, or the embedding model does not take it.`);
    }
  } catch (err) {
    log.warn({ code: 'VECTORS_NOT_RESTORED', count: lost.length, errorMessage: err.message },
      `[mem0-mcp] Could not ${lost.length ? 'make all of those vectors again' : 'check whether vectors are lost'}: ${err.message}. ` +
      'To try again, run `docker compose restart memory-server` in server/.');
  }
}
