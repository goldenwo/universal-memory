// cli/lib/collections.mjs — what a reindex does to Qdrant's collections and aliases.
//
// The server reads one public name (QDRANT_COLLECTION, `memories` by default). On a standard
// install that name is a collection the server created; after a reindex it is an alias for
// `memories_<hash>_<time>`. Qdrant refuses an alias while a collection has the name and cannot rename a
// collection, so the first move copies the old collection to another name, checks the copy, marks it
// with the alias `memories_set_aside`, deletes the original, and creates the alias (which removes the
// mark in the same request). Between the last two the name answers to nothing, for milliseconds and
// with the server stopped. Every entry is then in the copy and, re-embedded, in the new collection. A
// run that dies there is finished with --resume; a new run sees the mark and refuses, because it would
// start from nothing or from a collection that a server has created since. Every later reindex moves
// the alias in one atomic request.
//
// What a reindex deletes, all of it from here:
// - the original in that first move, after its copy has been checked (setAside);
// - a collection that a server made under the public name in that gap, while it has no entry (setAside);
// - a collection to which versions up to 1.32.1 gave a damaged stamp, which can hold API keys, when no
//   alias leads to it (clearLeftovers);
// - `memories_entities`, when it is empty (deleteIfEmpty).
// Everything else that earlier runs left is named, never deleted.
//
// The entries in use must also be the ones the run started from, by `fingerprint`: what a server wrote
// in between, during a pause or because it was not stopped, would be left behind.
//
// Nothing here goes through mem0: opening a mem0 Memory creates the collection when it is
// missing, which in that gap would put an empty one back under the public name.

import { createHash } from 'node:crypto';
import { SYSTEM_METADATA_IDS } from '../../server/lib/system-docs.mjs';

const BATCH = 100;
const ALIAS_ATTEMPTS = 3;

// UM's own records (the embedding stamp) are not entries.
const SYSTEM = SYSTEM_METADATA_IDS.map((value) => ({ key: 'id', match: { value } }));
const ENTRIES = { must_not: SYSTEM };

/** A refusal that already says everything; anything else gets the state of the move added. */
class Refusal extends Error {}

/** An alias for the copy that holds the entries of `alias`, there while nothing else leads to them. */
const markOf = (alias) => `${alias}_set_aside`;
const COPY = '_before_reindex_';

const reasonOf = (err) => err?.data?.status?.error ?? err?.message ?? String(err);

/**
 * The part of a mem0 Memory that UM's own read and write paths use: where the collection is.
 *
 * @param {{ host: string, port: number, headers?: object }} server - From qdrantConnection().
 * @param {string} collectionName
 */
export const memoryAt = (server, collectionName) =>
  ({ config: { vectorStore: { config: { ...server, collectionName } } } });

/**
 * @param {object} client - A `@qdrant/js-client-rest` client.
 * @param {{ write: (s: string) => void }} out - Where removals are reported.
 */
export function createCollections(client, out) {
  // From the list: GET /collections/<name>/exists is missing before Qdrant 1.8.
  const exists = async (name) => (await client.getCollections()).collections.some((c) => c.name === name);
  const countAll = async (name) => (await client.count(name, { exact: true })).count;

  /** Every point of `name`, in batches. */
  async function* batches(name, request) {
    let offset;
    do {
      const page = await client.scroll(name, { limit: BATCH, offset, with_payload: true, with_vector: false, ...request });
      if (page.points.length > 0) yield page.points;
      offset = page.next_page_offset;
    } while (offset != null);
  }

  /** Changes when an entry of `name` is added, removed or altered. */
  async function fingerprint(name) {
    const seen = [];
    for await (const points of batches(name, { filter: ENTRIES })) {
      for (const { id, payload } of points) {
        seen.push(`${id} ${JSON.stringify(Object.entries(payload ?? {}).sort(([a], [b]) => (a < b ? -1 : 1)))}`);
      }
    }
    return createHash('sha256').update(seen.sort().join('\n')).digest('hex');
  }

  /** What `name` is: `alias` (of `collection`), `collection` (itself) or `missing`. */
  async function resolve(name) {
    const { aliases } = await client.getAliases();
    const alias = aliases.find((a) => a.alias_name === name);
    if (alias) return { kind: 'alias', collection: alias.collection_name };
    return await exists(name) ? { kind: 'collection', collection: name } : { kind: 'missing', collection: null };
  }

  /** The number of entries in `name`, one user's when `userId` is given. */
  async function count(name, { userId } = {}) {
    const must = userId === undefined ? [] : [{ key: 'userId', match: { value: userId } }];
    return (await client.count(name, { exact: true, filter: { ...ENTRIES, must } })).count;
  }

  /** UM's own records in `name`: their payloads. */
  async function systemRecords(name) {
    return (await client.scroll(name, { limit: BATCH, filter: { should: SYSTEM }, with_payload: true })).points.map((p) => p.payload);
  }

  /** An empty collection set up like `source`, for vectors of `size` (omitted: the same size). */
  async function createLike(source, name, size) {
    const { vectors, sparse_vectors, on_disk_payload } = (await client.getCollection(source)).config.params;
    await client.createCollection(name, { vectors: { ...vectors, size: size ?? vectors.size }, sparse_vectors, on_disk_payload });
  }

  /**
   * Deletes what versions up to 1.32.1 rebuilt with a damaged stamp: that is the whole mem0 setup and can
   * hold provider API keys. Names every other collection of an earlier reindex. By its name one can also
   * be something the user made (a date is eight hex digits).
   */
  async function clearLeftovers(alias) {
    const { aliases } = await client.getAliases();
    const unused = [];
    for (const { name } of (await client.getCollections()).collections) {
      if (!name.startsWith(`${alias}_`) || aliases.some((a) => a.collection_name === name)) continue;
      const rebuilt = /^[0-9a-f]{8}(_\d{17})?$/.test(name.slice(alias.length + 1));
      if (rebuilt && (await systemRecords(name)).some((r) => r.stamp?.memory)) {
        out.write(`[reindex] removing ${name}, which nothing uses: an earlier version stored its whole provider setup there, which can hold API keys\n`);
        await client.deleteCollection(name);
      } else if (rebuilt || name.startsWith(`${alias}${COPY}`)) {
        unused.push(name);
      }
    }
    if (unused.length > 0) {
      out.write(
        `[reindex] not used by the server, and left alone: ${unused.join(', ')}. They are from earlier reindexes, or yours. ` +
        'Look at what they hold, and delete them in Qdrant if you do not need them\n',
      );
    }
  }

  /** The empty collection to rebuild `alias` into, for vectors of `size`. */
  async function createTarget({ alias, target, size }) {
    await clearLeftovers(alias);
    await createLike(alias, target, size);
  }

  /** When the stamp of `name` was written. A collection gets it once, and a copy has the original's. */
  const stampedAt = async (name) => (await systemRecords(name))[0]?.createdAt;

  /**
   * The copy that holds the entries of `alias`, when a first move removed the original and did not
   * get to the alias; else null. The mark says which copy; it is set right before the delete, so
   * the original can still be there, and a server may have created a new collection since. Only the
   * two stamps tell these apart: without both, `sure` is false.
   *
   * @returns {Promise<{ saved: string, sure: boolean }|null>}
   */
  async function movedTo(alias) {
    const saved = (await client.getAliases()).aliases.find((a) => a.alias_name === markOf(alias))?.collection_name;
    if (!saved?.startsWith(`${alias}${COPY}`)) return null;
    const { kind } = await resolve(alias);
    if (kind === 'alias') return null;
    if (kind === 'missing') return { saved, sure: true };
    const [now, then] = [await stampedAt(alias), await stampedAt(saved)];
    if (now === undefined || then === undefined) return { saved, sure: false };
    return now === then ? null : { saved, sure: true };
  }

  /** Refuses when a first move of `alias` stopped in the gap: a run that went on would leave its entries behind. */
  async function refuseInterrupted(alias) {
    const moved = await movedTo(alias);
    if (moved === null) return;
    const { saved, sure } = moved;
    if (!sure) {
      throw new Refusal(
        `an earlier reindex stopped partway. It copied ${alias} to ${saved} (${await count(saved)} entries), and ${alias} now holds ` +
        `${await count(alias)}: it can be the original, or a new collection that a server created since. Nothing was changed. ` +
        `If ${alias} has your entries, delete the alias ${markOf(alias)} in Qdrant and run reindex again without --resume. ` +
        `If it does not, keep ${saved}: it is the only place that has them`,
      );
    }
    const recreated = (await resolve(alias)).kind === 'collection';
    const inTheWay = recreated ? `delete the collection ${alias} (look first: it holds ${await count(alias)} entries stored since) and ` : '';
    throw new Refusal(
      `an earlier reindex stopped partway: the ${await count(saved)} entries of ${alias} are in ${saved}, and ${alias} ` +
      `${recreated ? 'is a new collection that was created since' : 'does not exist'}. ` +
      'Run the same command in the same folder with --resume added to finish it. If that is refused or its checkpoint file is gone, ' +
      `put the old entries back in Qdrant: ${inTheWay}create an alias ${alias} for ${saved}. Then run reindex again without --resume`,
    );
  }

  /**
   * Frees the name `name` for the alias: copies the collection to `savedAs`, checks the copy, marks
   * it and deletes the collection. After a stop in the gap there is only the rest to do.
   *
   * @returns {Promise<string>} the copy that holds the old entries
   */
  async function setAside(name, savedAs, expected, target) {
    const { kind } = await resolve(name);
    const moved = await movedTo(name);
    if (moved !== null && (moved.sure || await fingerprint(name) !== expected)) {
      const { saved, sure } = moved;
      // Another run may have removed the original, after a server stored more in it.
      const complete = await fingerprint(saved) === expected;
      const entries = kind === 'missing' ? 0 : await count(name); // last, for the delete below
      if (!complete || (entries > 0 && !sure)) await refuseInterrupted(name);
      if (kind === 'missing') return saved;
      if (entries > 0) {
        throw new Refusal(
          `${name} was created again after its entries were saved in ${saved}, and ${entries} entries were written to it since. ` +
          `Nothing was changed. If you do not need those, delete the collection ${name} in Qdrant and run again with --resume`,
        );
      }
      await client.deleteCollection(name);
      return saved;
    }
    if (kind === 'missing') {
      throw new Refusal(`${name} no longer exists in Qdrant, and no reindex removed it. The rebuilt entries are in ${target}`);
    }
    const begun = await exists(savedAs);
    await requireUnchanged(name, expected, begun ? [savedAs, target] : [target]);
    if (!begun) await createLike(name, savedAs);
    for await (const points of batches(name, { with_vector: true })) {
      await client.upsert(savedAs, { wait: true, points: points.map(({ id, vector, payload }) => ({ id, vector, payload })) });
    }
    // Again, now and right before the delete: the copying took time.
    await requireUnchanged(name, expected, [savedAs, target]);
    if (await fingerprint(savedAs) !== expected) throw new Error(`${savedAs} is not a true copy of ${name}`);
    await client.updateCollectionAliases({
      actions: [
        { delete_alias: { alias_name: markOf(name) } },
        { create_alias: { alias_name: markOf(name), collection_name: savedAs } },
      ],
    });
    await requireUnchanged(name, expected, [savedAs, target]);
    await client.deleteCollection(name);
    return savedAs;
  }

  /**
   * Refuses when the entries in `name` are not the ones the run started from. `unused` are the
   * collections this run made, which the next one does not clean up.
   */
  async function requireUnchanged(name, expected, unused = []) {
    if (await fingerprint(name) === expected) return;
    throw new Refusal(
      `the entries in ${name} changed after this reindex read them, so the rebuilt collection is out of date; ${name} is still in use. ` +
      'Stop the server, keep it stopped, and run again without --resume' +
      (unused.length > 0 ? `. Not in use, so you can delete them in Qdrant: ${unused.join(', ')}` : ''),
    );
  }

  /**
   * Points `alias` at `collection`. When a collection has that name, it is moved to `savedAs`
   * first (see the top of this file). `expected` is the fingerprint of the entries in use when
   * the rebuild read them.
   *
   * @returns {Promise<string|null>} the collection that still holds the old entries
   */
  async function updateAlias({ alias, collection, savedAs, expected }) {
    for (let attempt = 1; ; attempt += 1) {
      const now = await resolve(alias);
      // Done already: an earlier run stopped between the alias and its checkpoint.
      if (now.collection === collection) return await exists(savedAs) ? savedAs : null;
      let oldEntries = now.collection ?? savedAs;
      try {
        if (now.kind === 'alias') await requireUnchanged(alias, expected, [collection]);
        else oldEntries = await setAside(alias, savedAs, expected, collection);
        await client.updateCollectionAliases({
          actions: [
            { delete_alias: { alias_name: alias } },
            { create_alias: { alias_name: alias, collection_name: collection } },
            { delete_alias: { alias_name: markOf(alias) } },
          ],
        });
      } catch (err) {
        if (err instanceof Refusal) throw err;
        // The name is a collection again: a container that keeps restarting can create an empty
        // one between the delete and the alias. The status differs by Qdrant version.
        if (/already exists/i.test(reasonOf(err)) && attempt < ALIAS_ATTEMPTS) continue;
        // A delete whose answer was lost can have gone through: then they are in the marked copy.
        const moved = await movedTo(alias).catch(() => null);
        throw new Error(
          `could not point ${alias} at the rebuilt collection: ${reasonOf(err)}. ` +
          `No entry is lost: the old ones are in ${moved?.saved ?? oldEntries}, the rebuilt ones in ${collection}. ` +
          'Run the same command again with --resume added to finish',
          { cause: err },
        );
      }
      return await exists(oldEntries) ? oldEntries : null;
    }
  }

  /** Deletes `name` if it is there and holds nothing at all. */
  async function deleteIfEmpty(name) {
    if (await exists(name) && await countAll(name) === 0) await client.deleteCollection(name);
  }

  return { resolve, count, fingerprint, requireUnchanged, createTarget, refuseInterrupted, updateAlias, deleteIfEmpty };
}
