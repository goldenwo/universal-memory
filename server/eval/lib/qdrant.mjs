// server/eval/lib/qdrant.mjs — how the evaluations reach Qdrant: with the server's own settings,
// the password included (lib/qdrant-connection.mjs). Importing this loads no SDK.

import { qdrantConnection } from '../../lib/qdrant-connection.mjs';

/**
 * A Qdrant client, and `vectorStore(collectionName)`: mem0's setting for a collection on that
 * same Qdrant. `options` go to the client and win over the environment.
 */
export async function connectQdrant({ env = process.env, ...options } = {}) {
  const connection = { ...qdrantConnection(env), ...options };
  const { host, port, headers } = connection;
  const { QdrantClient } = await import('@qdrant/js-client-rest');
  const client = new QdrantClient(connection);
  // Like the server's qdrantStoreConfig: mem0 cannot send a password, so then it gets this client.
  const vectorStore = (collectionName) => ({
    provider: 'qdrant',
    config: { host, port, collectionName, ...(headers ? { client } : {}) },
  });
  return { client, host, port, vectorStore };
}

/**
 * Throws when mem0 searched `collection` without its keyword search, by meaning alone: a mem0 arm
 * then measures less than mem0 does, and mem0 only warns. It does so in a collection it did not
 * create itself, on Qdrant before 1.15.2, and from the first write that fails, which it repeats
 * without the keyword vector. Each leaves a point without that vector. Call it after the last add().
 */
export async function assertMem0KeywordSearch(client, collection) {
  const { count } = await client.count(collection, { filter: { must_not: [{ has_vector: 'bm25' }] }, exact: true });
  if (count > 0) throw new Error(`mem0's keyword search was off in ${collection}: ${count} points have no bm25 vector`);
}
