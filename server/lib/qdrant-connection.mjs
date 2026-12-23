/**
 * server/lib/qdrant-connection.mjs — where Qdrant is and how to sign in to it, from the
 * environment. The server and the CLIs build every Qdrant client from this.
 *
 * The password keeps Qdrant's own setting name, QDRANT__SERVICE__API_KEY. docker-compose.yml
 * passes it to both containers by that name, so an install without one leaves it unset. Mapped
 * from another name it would arrive empty, and an empty key makes Qdrant refuse everyone.
 *
 * It travels as a header, not as the client's `apiKey` option: that option switches the client
 * to https, and on plain http, which is what the compose network speaks, it prints a warning
 * for every client.
 */

import { requireCheckedKnob } from './checked-knobs.mjs';

/** Options for `new QdrantClient(...)`. */
export function qdrantConnection(env = process.env) {
  const key = env.QDRANT__SERVICE__API_KEY;
  return {
    host: env.QDRANT_HOST || 'localhost',
    port: requireCheckedKnob('QDRANT_PORT', env),
    ...(key ? { headers: { 'api-key': key } } : {}),
  };
}

/**
 * mem0's `vectorStore.config`. mem0 knows no header option, so with a password it gets a
 * finished client; getRealClient (qdrant-client-resolver.mjs) then hands out the same one.
 */
export async function qdrantStoreConfig(env, collectionName) {
  const connection = qdrantConnection(env);
  const { host, port, headers } = connection;
  if (!headers) return { host, port, collectionName };
  const { QdrantClient } = await import('@qdrant/js-client-rest');
  return { host, port, collectionName, client: new QdrantClient(connection) };
}
