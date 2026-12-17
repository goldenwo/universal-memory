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
 * that does not exist yet and refuses a vector of the wrong size. `createMs` delays creation.
 */
export function fakeQdrant({ createMs = 0 } = {}) {
  const collections = new Map();
  const handle = async (method, pathname, body) => {
    const [, root, name, ...rest] = pathname.split('/');
    if (root !== 'collections') return json({ title: 'qdrant', version: '1.18.0' });
    const ok = (result) => json({ result, status: 'ok', time: 0 });
    const fail = (status, error) => json({ status: { error }, time: 0 }, status);
    const op = rest.join('/');
    if (op === '' && method === 'PUT') {
      if (createMs) await new Promise((r) => { setTimeout(r, createMs); });
      if (collections.has(name)) return fail(409, `Collection \`${name}\` already exists!`);
      collections.set(name, { size: body.vectors.size, points: new Map() });
      return ok(true);
    }
    const held = collections.get(name);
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
    if (op === 'points/scroll') {
      const user = body.filter?.must?.find((c) => c.key === 'userId')?.match.value;
      return ok({ points: [...held.points.values()].filter((p) => !user || p.payload.userId === user), next_page_offset: null });
    }
    return fail(500, `unexpected ${method} ${pathname}`);
  };
  return { collections, handle };
}

/**
 * Points fetch and process.env at the fakes until the returned function is called. `env` is laid
 * over Ollama-everywhere defaults; an `undefined` value unsets the variable. `hosts` adds more
 * answers, as { origin: (pathname, body) => Response }. `requests` collects every URL asked for.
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
  const fetchMock = t.mock.method(globalThis, 'fetch', async (input, init) => {
    const req = new Request(input, init);
    const url = new URL(req.url);
    requests.push(req.url);
    const text = await req.text();
    const body = text ? JSON.parse(text) : undefined;
    if (url.origin === OLLAMA) return ollama(url.pathname, body);
    if (url.origin === QDRANT) return qdrant.handle(req.method, url.pathname, body);
    if (hosts[url.origin]) return hosts[url.origin](url.pathname, body);
    throw new TypeError(`fetch failed: ${url.origin} is not part of this test`);
  });
  return {
    requests,
    restore: () => {
      fetchMock.mock.restore();
      put(before);
    },
  };
}
