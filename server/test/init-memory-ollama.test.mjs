/**
 * The server's real boot path (initMemory) with Ollama embeddings. Only the network is
 * faked: mem0, its Ollama embedder and Qdrant client, umAdd and the stamp guard are the
 * real code, so this covers what the injected-stub tests in init-memory-stamp-guard
 * cannot see.
 *
 * Why this file exists: the guard took the expected vector size from the pricing table
 * alone, which has no Ollama models, so every Ollama boot ended in exit(1). CI missed it
 * because smoke.sh skipped its Ollama boot when no daemon was running.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import { initMemory } from '../mem0-mcp-http.mjs';
import { _setLogStreamForTest } from '../lib/logger.mjs';
import { tempDir } from './helpers/tmpdir.mjs';

const OLLAMA = 'http://ollama.test:11434';
const QDRANT = 'http://qdrant.test:6333';

const json = (body, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { 'content-type': 'application/json' },
});

/** An Ollama daemon whose library holds `models` ({ name: vector size }); `pulled` are on disk. */
function fakeOllama({ models, pulled = Object.keys(models) }) {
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

/** The part of Qdrant a boot uses. Like the real one, it refuses a vector of the wrong size. */
function fakeQdrant() {
  const collections = new Map();
  const handle = async (method, pathname, body) => {
    const [, root, name, ...rest] = pathname.split('/');
    if (root !== 'collections') return json({ title: 'qdrant', version: '1.18.0' });
    const ok = (result) => json({ result, status: 'ok', time: 0 });
    const fail = (status, error) => json({ status: { error }, time: 0 }, status);
    const op = rest.join('/');
    const held = collections.get(name);
    if (op === '' && method === 'PUT') {
      if (held) return fail(409, `Collection \`${name}\` already exists!`);
      collections.set(name, { size: body.vectors.size, points: new Map() });
      return ok(true);
    }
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
    if (op === 'points/scroll') {
      const user = body.filter?.must?.find((c) => c.key === 'userId')?.match.value;
      return ok({ points: [...held.points.values()].filter((p) => !user || p.payload.userId === user), next_page_offset: null });
    }
    return fail(500, `unexpected ${method} ${pathname}`);
  };
  return { collections, handle };
}

/** Boots through initMemory() against the fakes; resolves to what the boot left behind. */
async function boot(t, { qdrant = fakeQdrant(), ollama, model }) {
  const env = {
    UM_EMBEDDING_PROVIDER: 'ollama',
    UM_FACTS_PROVIDER: 'ollama',
    UM_EMBEDDING_MODEL: model,
    OLLAMA_HOST: OLLAMA,
    QDRANT_HOST: 'qdrant.test',
    QDRANT_PORT: '6333',
    QDRANT_COLLECTION: 'memories',
    MEM0_HISTORY_DB_PATH: path.join(tempDir('um-ollama-boot-'), 'history.db'),
    UM_TEST_MOCK_SDK: undefined,
  };
  const before = Object.fromEntries(Object.keys(env).map((k) => [k, process.env[k]]));
  const put = (vars) => {
    for (const [k, v] of Object.entries(vars)) {
      if (v === undefined) delete process.env[k];
      else process.env[k] = v;
    }
  };
  put(env);

  const fetchMock = t.mock.method(globalThis, 'fetch', async (input, init) => {
    const req = new Request(input, init);
    const url = new URL(req.url);
    const text = await req.text();
    const body = text ? JSON.parse(text) : undefined;
    if (url.origin === OLLAMA) return ollama(url.pathname, body);
    if (url.origin === QDRANT) return qdrant.handle(req.method, url.pathname, body);
    throw new TypeError(`fetch failed: ${url.origin} is not part of this test`);
  });
  const exitMock = t.mock.method(process, 'exit', (code) => { throw new Error(`process.exit(${code})`); });
  // initMemory waits 2 s between its 30 tries; a boot that fails must not take a minute here.
  const realSetTimeout = globalThis.setTimeout;
  const timeoutMock = t.mock.method(globalThis, 'setTimeout',
    (fn, ms, ...args) => realSetTimeout(fn, ms === 2000 ? 0 : ms, ...args));
  try {
    const memory = await initMemory();
    const held = qdrant.collections.get('memories');
    const stamps = [...held.points.values()].filter((p) => p.payload.id === '_um_embedding_stamp');
    return { memory, qdrant, size: held.size, stamps: stamps.map((p) => p.payload.stamp) };
  } finally {
    fetchMock.mock.restore();
    exitMock.mock.restore();
    timeoutMock.mock.restore();
    put(before);
  }
}

test('Ollama with the default model: the server boots and stamps the collection', async (t) => {
  const { memory, size, stamps } = await boot(t, {
    ollama: fakeOllama({ models: { 'nomic-embed-text': 768, llama3: 4096 } }),
  });
  assert.ok(memory);
  assert.equal(size, 768);
  assert.deepEqual(stamps, [{ provider: 'ollama', model: 'nomic-embed-text', dim: 768 }]);
});

test('a blank UM_EMBEDDING_MODEL means the default model on the write path too, not a model named ""', async (t) => {
  const { stamps } = await boot(t, {
    model: '',
    ollama: fakeOllama({ models: { 'nomic-embed-text': 768, llama3: 4096 } }),
  });
  assert.deepEqual(stamps, [{ provider: 'ollama', model: 'nomic-embed-text', dim: 768 }]);
});

test('Ollama with another model: the collection and the stamp take that model\'s own size', async (t) => {
  const { size, stamps } = await boot(t, {
    model: 'mxbai-embed-large',
    ollama: fakeOllama({ models: { 'mxbai-embed-large': 1024, llama3: 4096 } }),
  });
  assert.equal(size, 1024);
  assert.deepEqual(stamps, [{ provider: 'ollama', model: 'mxbai-embed-large', dim: 1024 }]);
});

test('Ollama with the default model not pulled yet: boot waits for the pull', async (t) => {
  const { stamps } = await boot(t, {
    ollama: fakeOllama({ models: { 'nomic-embed-text': 768, llama3: 4096 }, pulled: [] }),
  });
  assert.deepEqual(stamps, [{ provider: 'ollama', model: 'nomic-embed-text', dim: 768 }]);
});

test('Ollama restart on a stamped collection: boots again and leaves the one stamp alone', async (t) => {
  const ollama = fakeOllama({ models: { 'all-minilm': 384, llama3: 4096 } });
  const first = await boot(t, { model: 'all-minilm', ollama });
  const second = await boot(t, { model: 'all-minilm', ollama, qdrant: first.qdrant });
  assert.deepEqual(second.stamps, [{ provider: 'ollama', model: 'all-minilm', dim: 384 }]);
});

/** Boots a server that must refuse; resolves to its fatal log lines and how often it opened the collection. */
async function refusedBoot(t, { qdrant, ...opts }) {
  const lines = [];
  _setLogStreamForTest({ write: (s) => { lines.push(s); } });
  t.mock.method(console, 'error', () => {}); // mem0 prints the size error with its stack
  let opens = 0;
  const counted = {
    ...qdrant,
    handle: (method, pathname, body) => {
      if (method === 'PUT' && pathname === '/collections/memories') opens += 1;
      return qdrant.handle(method, pathname, body);
    },
  };
  try {
    await assert.rejects(() => boot(t, { ...opts, qdrant: counted }), /process\.exit\(1\)/);
  } finally {
    _setLogStreamForTest(null);
  }
  return { fatal: lines.map((l) => JSON.parse(l)).filter((l) => l.level === 'fatal'), opens };
}

test('switching to a model of another vector size: the boot stops at once and says to reindex', async (t) => {
  const ollama = fakeOllama({ models: { 'nomic-embed-text': 768, 'all-minilm': 384, llama3: 4096 } });
  const { qdrant } = await boot(t, { ollama });
  const { fatal, opens } = await refusedBoot(t, { ollama, qdrant, model: 'all-minilm' });
  assert.equal(fatal.length, 1);
  assert.equal(fatal[0].code, 'EMBEDDING_STAMP_MISMATCH');
  assert.match(fatal[0].msg, /nomic-embed-text dim=768.*all-minilm dim=384.*um-cli reindex --confirm/);
  assert.ok(opens <= 2, `mem0 opens it once and retries once; waiting longer cannot change its size (${opens} tries)`);
});

test('a collection of another vector size that has no stamp: the boot says to reindex and stamps nothing', async (t) => {
  const ollama = fakeOllama({ models: { 'nomic-embed-text': 768, 'all-minilm': 384, llama3: 4096 } });
  const { qdrant } = await boot(t, { ollama });
  qdrant.collections.get('memories').points.clear();
  const { fatal } = await refusedBoot(t, { ollama, qdrant, model: 'all-minilm' });
  assert.equal(fatal.length, 1);
  assert.match(fatal[0].msg, /wrong vector size.*ollama\/all-minilm.*um-cli reindex --confirm/);
  assert.equal(qdrant.collections.get('memories').points.size, 0);
});

test('Ollama down: no boot, no stamp, and the fatal line names the embedding model rather than Qdrant', async (t) => {
  const errors = [];
  t.mock.method(console, 'error', (...args) => errors.push(args.map(String).join(' ')));
  const qdrant = fakeQdrant();
  const down = async () => { throw new TypeError('fetch failed'); };
  await assert.rejects(() => boot(t, { ollama: down, qdrant }), /auto-detect embedding dimension/);
  assert.equal(qdrant.collections.has('memories'), false);
  const fatal = errors.filter((line) => line.includes('FATAL'));
  assert.equal(fatal.length, 1);
  assert.match(fatal[0], /embedding model unreachable after 30 attempts.*ollama.*fetch failed/i);
  assert.doesNotMatch(fatal[0], /qdrant/i);
});
