// server/test/helpers/fake-ollama-qdrant.mjs — an Ollama daemon and a Qdrant server behind a
// stubbed fetch, so a test can run the real boot or reindex code (mem0, its clients, umAdd, the
// stamp) with nothing but the network replaced.

import { tempDir } from './tmpdir.mjs';
import { join } from 'node:path';

export const OLLAMA = 'http://ollama.test:11434';
export const QDRANT = 'http://qdrant.test:6333';

const json = (body, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { 'content-type': 'application/json' },
});

/** An Ollama daemon whose library holds `models` ({ name: vector size }); `pulled` are on disk. */
export function fakeOllama({ models, pulled = Object.keys(models) }) {
  const onDisk = new Set(pulled);
  const vector = (model) => new Array(models[model]).fill(0.5);
  return async (pathname, body) => {
    if (pathname === '/api/tags') return json({ models: [...onDisk].map((m) => ({ name: `${m}:latest` })) });
    if (pathname === '/api/pull') {
      onDisk.add(body.model ?? body.name); // the ollama client sends the older `name`
      return json({ status: 'success' });
    }
    if (!onDisk.has(body?.model)) return json({ error: `model "${body?.model}" not found` }, 404);
    if (pathname === '/api/embed') return json({ embeddings: [vector(body.model)] });
    if (pathname === '/api/embeddings') return json({ embedding: vector(body.model) });
    return json({ error: `unexpected ${pathname}` }, 500);
  };
}

/**
 * The part of Qdrant a boot and a rebuild use. Like the real one, it answers 404 for a collection
 * that does not exist yet and refuses a vector of the wrong size. `createMs` delays creation; with
 * a `password`, useFakeNetwork answers 401 to every request that does not carry it.
 */
export function fakeQdrant({ createMs = 0, password } = {}) {
  const collections = new Map();
  const aliases = new Map();
  const meets = (point) => (c) => point.payload[c.key] === c.match.value;
  const matching = (held, { must = [], must_not: mustNot = [] } = {}) => [...held.points.values()]
    .filter((p) => must.every(meets(p)) && !mustNot.some(meets(p)));
  const handle = async (method, pathname, body) => {
    const [, root, name, ...rest] = pathname.split('/');
    const ok = (result) => json({ result, status: 'ok', time: 0 });
    if (root === 'aliases') return ok({ aliases: [...aliases].map(([alias_name, collection_name]) => ({ alias_name, collection_name })) });
    if (root !== 'collections') return json({ title: 'qdrant', version: '1.18.0' });
    if (name === undefined && method === 'GET') return ok({ collections: [...collections.keys()].map((n) => ({ name: n })) });
    const fail = (status, error) => json({ status: { error }, time: 0 }, status);
    if (name === 'aliases' && method === 'POST') {
      for (const { create_alias: made, delete_alias: gone } of body.actions) {
        if (gone) aliases.delete(gone.alias_name);
        if (!made) continue;
        if (collections.has(made.alias_name)) return fail(409, `Collection \`${made.alias_name}\` already exists!`);
        aliases.set(made.alias_name, made.collection_name);
      }
      return ok(true);
    }
    const op = rest.join('/');
    if (op === '' && method === 'DELETE') return ok(collections.delete(name));
    if (op === 'exists') return ok({ exists: collections.has(aliases.get(name) ?? name) });
    if (op === '' && method === 'PUT') {
      if (createMs) await new Promise((r) => { setTimeout(r, createMs); });
      if (collections.has(name)) return fail(409, `Collection \`${name}\` already exists!`);
      collections.set(name, { size: body.vectors.size, points: new Map() });
      return ok(true);
    }
    const held = collections.get(aliases.get(name) ?? name);
    if (!held) return fail(404, `Collection \`${name}\` doesn't exist!`);
    if (op === '') return ok({ config: { params: { vectors: { size: held.size }, sparse_vectors: { bm25: {} } } } });
    if (op === 'index') return ok({ operation_id: 0, status: 'completed' });
    if (op === 'points' && method === 'PUT') {
      for (const p of body.points) {
        if (p.vector.length !== held.size) {
          return fail(400, `Vector dimension error: expected dim: ${held.size}, got ${p.vector.length}`);
        }
        held.points.set(p.id, p);
      }
      return ok({ operation_id: 0, status: 'completed' });
    }
    if (op === 'points/search') {
      return body.vector.length === held.size ? ok([]) : fail(400, `Vector dimension error: expected dim: ${held.size}, got ${body.vector.length}`);
    }
    if (op === 'points/scroll') return ok({ points: matching(held, body.filter), next_page_offset: null });
    if (op === 'points/count') return ok({ count: matching(held, body.filter).length });
    return fail(500, `unexpected ${method} ${pathname}`);
  };
  return { collections, handle, password };
}

/**
 * Points fetch and process.env at the fakes until the returned function is called. `env` is laid
 * over Ollama-everywhere defaults; an `undefined` value unsets the variable. `hosts` adds more
 * answers, as { origin: (pathname, body) => Response }. `requests` collects every URL asked for,
 * `passwords` the one sent with each request to Qdrant (null for none).
 * Any other host fails the way an unreachable one does.
 *
 * Not enough for openai embeddings: mem0 bundles its own OpenAI client, which uses node-fetch, so
 * its calls would leave the machine. Point OPENAI_BASE_URL at a loopback server for those, as
 * init-memory-model-size.test.mjs does.
 */
export function useFakeNetwork(t, { ollama, qdrant, hosts = {}, env: overrides = {} }) {
  const env = {
    UM_EMBEDDING_PROVIDER: 'ollama',
    UM_FACTS_PROVIDER: 'ollama',
    UM_EMBEDDING_MODEL: undefined,
    OLLAMA_HOST: OLLAMA,
    QDRANT_HOST: 'qdrant.test',
    QDRANT_PORT: '6333',
    QDRANT_COLLECTION: 'memories',
    QDRANT__SERVICE__API_KEY: undefined,
    MEM0_HISTORY_DB_PATH: join(tempDir('um-fake-network-'), 'history.db'),
    UM_TEST_MOCK_SDK: undefined,
    ...overrides,
  };
  const before = Object.fromEntries(Object.keys(env).map((k) => [k, process.env[k]]));
  const put = (vars) => {
    for (const [k, v] of Object.entries(vars)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  };
  put(env);
  const requests = [];
  const passwords = [];
  const fetchMock = t.mock.method(globalThis, 'fetch', async (input, init) => {
    const req = new Request(input, init);
    const url = new URL(req.url);
    requests.push(req.url);
    const text = await req.text();
    const body = text ? JSON.parse(text) : undefined;
    if (url.origin === OLLAMA) return ollama(url.pathname, body);
    if (url.origin === QDRANT) {
      const sent = req.headers.get('api-key');
      passwords.push(sent);
      if (qdrant.password && sent !== qdrant.password) {
        return new Response('Must provide an API key or an Authorization bearer token', { status: 401, statusText: 'Unauthorized' });
      }
      return qdrant.handle(req.method, url.pathname, body);
    }
    if (hosts[url.origin]) return hosts[url.origin](url.pathname, body);
    throw new TypeError(`fetch failed: ${url.origin} is not part of this test`);
  });
  return {
    requests,
    passwords,
    restore: () => {
      fetchMock.mock.restore();
      put(before);
    },
  };
}
