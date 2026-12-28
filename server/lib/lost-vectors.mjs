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
 * Keep it for as long as docker-compose.yml has the qdrant-converter: people skip releases, and
 * nothing else notices these zeros.
 */
import { embedBatchOf, embedMany } from './embed.mjs';
import { getLogger } from './logger.mjs';
import { getRealClient } from './qdrant-client-resolver.mjs';
import { withRetry } from './retry.mjs';

// 63 s of waiting in all: providers count their limits per minute.
const RETRY = { maxRetries: 6, baseDelayMs: 1000 };

const OLD_QDRANT = 'Qdrant is still an old version: run `git pull` and then `./install.sh --upgrade` in server/, ' +
  'and check whether your docker-compose.override.yml names a Qdrant image';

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

/** Yields `points` with a new vector each, in one or more parts, without those whose text the model makes none for. */
async function* withVectors(points, again) {
  let vectors;
  try {
    ({ vectors } = await again(() => embedMany(points.map((p) => p.payload.data))));
  } catch {
    // Is it these texts, or the provider? In the second case a plain word fails too, which ends the repair.
    await embedMany(['memory']);
    if (points.length === 1) return;
    const half = Math.ceil(points.length / 2);
    yield* withVectors(points.slice(0, half), again);
    yield* withVectors(points.slice(half), again);
    return;
  }
  yield points.map((point, i) => ({ ...point, vector: vectors[i] })).filter((p) => p.vector?.length > 0);
}

/** Writes the vectors of `made`, but not to entries that were deleted or got another text since. */
async function write(client, collection, made) {
  let before = Infinity;
  for (;;) {
    const now = await client.retrieve(collection, { ids: made.map((p) => p.id), with_payload: ['data'] });
    const texts = new Map(now.map((p) => [p.id, p.payload?.data]));
    const points = made.filter((p) => texts.get(p.id) === p.payload.data).map(({ id, vector }) => ({ id, vector }));
    if (points.length === 0) return;
    try {
      await client.updateVectors(collection, { wait: true, points });
      return;
    } catch (err) {
      // One was deleted just now, and Qdrant left out others with it: again, as long as that makes them fewer.
      if (err.status !== 404 || points.length === before) throw err;
      before = points.length;
    }
  }
}

async function repair(client, collection, ids, again) {
  const limit = embedBatchOf();
  for (let i = 0; i < ids.length; i += limit.texts) {
    const points = await again(() => client.retrieve(collection, { ids: ids.slice(i, i + limit.texts), with_payload: ['data'] }));
    for (const batch of batchesOf(points.filter((p) => p.payload?.data && typeof p.payload.data === 'string'), limit.bytes)) {
      for await (const made of withVectors(batch, again)) await again(() => write(client, collection, made));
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
 * @param {{ maxRetries: number, baseDelayMs: number }} [args.retry] - for a provider or a Qdrant that is busy or down
 */
export async function restoreLostVectors({ memory, log = getLogger(), retry = RETRY }) {
  const again = (step) => withRetry(step, retry);
  let lost = [];
  try {
    const client = await getRealClient(memory);
    const collection = memory.config.vectorStore.config.collectionName;
    lost = await again(() => lostIds(client, collection));
    const count = lost.length;
    if (count === 0) return;
    log.warn({ code: 'VECTORS_LOST', count },
      `[mem0-mcp] Search cannot find ${count} memories, because their vectors are lost. An older Qdrant did that to stores in a Windows folder. ` +
      'Making the vectors again from the texts; there is nothing to do for you.');
    await repair(client, collection, lost, again);
    lost = await again(() => lostIds(client, collection));
    if (lost.length === 0) {
      log.info({ code: 'VECTORS_RESTORED', count }, `[mem0-mcp] Done: search finds those ${count} memories again. ` +
        `If the next start says the same, ${OLD_QDRANT}.`);
    } else {
      log.warn({ code: 'VECTORS_STILL_LOST', count: lost.length, ids: lost.slice(0, 100) },
        `[mem0-mcp] Search still cannot find ${lost.length} of them. They have no text, or the embedding model made no vector for them, or ${OLD_QDRANT}. ` +
        'The next start tries again.');
    }
  } catch (err) {
    // The message of the Qdrant client is only the name of the status; what Qdrant says is in `data`.
    log.warn({ code: 'VECTORS_NOT_RESTORED', errorMessage: err.cause?.data?.status?.error ?? err.message },
      `[mem0-mcp] ${lost.length ? 'The repair of those vectors did not finish: Qdrant or the embedding provider' : 'Could not check whether vectors are lost: Qdrant'} failed, see errorMessage. ` +
      'To try again, run `docker compose restart memory-server` in server/.');
  }
}
