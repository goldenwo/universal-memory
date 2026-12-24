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
