/**
 * The server's real boot path (initMemory) with the embedding models of the paid providers.
 * Only the network is faked: mem0, its embedders and Qdrant client, umAdd and the stamp guard
 * are the real code.
 *
 * Why this file exists: embedderConfig stated the default model's vector size for every model.
 * With text-embedding-3-large mem0 made a 1536 collection, UM's own writes came back at 3072,
 * and Qdrant refused the first one, the embedding stamp, so the server never started.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import path from 'node:path';
import { initMemory } from '../mem0-mcp-http.mjs';
import { umAdd } from '../lib/add.mjs';
import { getLogger } from '../lib/logger.mjs';
import { fakeQdrant } from './helpers/fake-qdrant.mjs';
import { tempDir } from './helpers/tmpdir.mjs';

const GOOGLE = 'https://generativelanguage.googleapis.com';
const QDRANT = 'http://qdrant.test:6333';

// What the live APIs return when a request names no size (the providers' documentation).
const NATIVE = {
  'text-embedding-3-small': 1536,
  'text-embedding-3-large': 3072,
  'gemini-embedding-2': 3072,
  'text-embedding-004': 768,
};

const vectorFor = (model, asked) => {
  const native = NATIVE[model];
  if (!native) return { error: `The model \`${model}\` does not exist` };
  if (asked > native) return { error: `Invalid value for 'dimensions' = ${asked}. Must be less than or equal to ${native}` };
  return { vector: new Array(asked ?? native).fill(0.5) };
};

/**
 * OpenAI's /embeddings on a loopback port. Stubbing fetch is not enough for this provider: the
 * client bundled with mem0 does not use fetch, so its requests would go out to the real API.
 * Both clients read OPENAI_BASE_URL.
 */
async function fakeOpenAI(t) {
  const server = http.createServer(async (req, res) => {
    let text = '';
    for await (const chunk of req) text += chunk;
    const { model, dimensions, encoding_format: format } = JSON.parse(text);
    const { error, vector } = vectorFor(model, dimensions);
    res.writeHead(error ? 400 : 200, { 'content-type': 'application/json' });
    if (error) return res.end(JSON.stringify({ error: { message: error, type: 'invalid_request_error' } }));
    const embedding = format === 'base64' ? Buffer.from(Float32Array.from(vector).buffer).toString('base64') : vector;
    return res.end(JSON.stringify({ object: 'list', model, data: [{ object: 'embedding', index: 0, embedding }], usage: { prompt_tokens: 1, total_tokens: 1 } }));
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  t.after(() => { server.closeAllConnections(); server.close(); });
  return `http://127.0.0.1:${server.address().port}`;
}

/** Boots through initMemory() against the fakes; `use` runs against the booted memory. */
async function boot(t, { provider, model, qdrant = fakeQdrant(), use = () => {} }) {
  const openai = await fakeOpenAI(t);
  const env = {
    UM_EMBEDDING_PROVIDER: provider,
    UM_FACTS_PROVIDER: provider,
    UM_EMBEDDING_MODEL: model,
    UM_OPENAI_API_KEY: 'sk-test-placeholder',
    UM_GOOGLE_API_KEY: 'AIza-test-placeholder',
    OPENAI_BASE_URL: `${openai}/v1`,
    QDRANT_HOST: 'qdrant.test',
    QDRANT_PORT: '6333',
    QDRANT_COLLECTION: 'memories',
    MEM0_HISTORY_DB_PATH: path.join(tempDir('um-model-size-'), 'history.db'),
    UM_FACTS_MODEL: undefined,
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

  const realFetch = globalThis.fetch;
  const fetchMock = t.mock.method(globalThis, 'fetch', async (input, init) => {
    const req = new Request(input, init);
    const url = new URL(req.url);
    if (url.origin === openai) return realFetch(input, init);
    const text = await req.text();
    const body = text ? JSON.parse(text) : undefined;
    if (url.origin === QDRANT) return qdrant.handle(req.method, url.pathname, body);
    if (url.origin === GOOGLE) {
      const [, asked] = url.pathname.match(/models\/([^:]+):batchEmbedContents$/) ?? [];
      const { error, vector } = vectorFor(asked, body.requests[0].outputDimensionality);
      return error
        ? Response.json({ error: { code: 400, message: error } }, { status: 400 })
        : Response.json({ embeddings: [{ values: vector }] });
    }
    throw new TypeError(`fetch failed: ${url.origin} is not part of this test`);
  });
  const exitMock = t.mock.method(process, 'exit', (code) => { throw new Error(`process.exit(${code})`); });
  // initMemory waits 2 s between its 30 tries; a boot that fails must not take a minute here.
  const realSetTimeout = globalThis.setTimeout;
  const timeoutMock = t.mock.method(globalThis, 'setTimeout',
    (fn, ms, ...args) => realSetTimeout(fn, ms === 2000 ? 0 : ms, ...args));
  try {
    await use(await initMemory());
    const held = qdrant.collections.get('memories');
    const points = [...held.points.values()];
    return {
      qdrant,
      size: held.size,
      stamps: points.filter((p) => p.payload.id === '_um_embedding_stamp').map((p) => p.payload.stamp),
      memories: points.filter((p) => p.payload.id !== '_um_embedding_stamp'),
    };
  } finally {
    fetchMock.mock.restore();
    exitMock.mock.restore();
    timeoutMock.mock.restore();
    put(before);
  }
}

for (const { provider, model, dim, stamped = model } of [
  { provider: 'openai', model: 'text-embedding-3-large', dim: 3072 },
  // What existing collections use: this size must never move.
  { provider: 'openai', model: 'text-embedding-3-small', dim: 1536 },
  { provider: 'openai', model: undefined, dim: 1536, stamped: 'text-embedding-3-small' },
  { provider: 'google', model: 'gemini-embedding-2', dim: 3072 },
  { provider: 'google', model: 'text-embedding-004', dim: 768 },
]) {
  test(`${provider}/${model ?? '(model unset)'}: the server boots on a ${dim} collection, stamps it and stores a memory`, async (t) => {
    const { size, stamps, memories } = await boot(t, {
      provider,
      model,
      use: (memory) => umAdd({ memory, text: 'the deploy runs on Fridays', userId: 'u', infer: false }),
    });
    assert.equal(size, dim);
    assert.deepEqual(stamps, [{ provider, model: stamped, dim }]);
    assert.equal(memories.length, 1);
    assert.equal(memories[0].vector.length, dim);
  });
}

test('a restart on the same model boots again and leaves the one stamp alone', async (t) => {
  const large = { provider: 'openai', model: 'text-embedding-3-large' };
  const { qdrant } = await boot(t, large);
  const { stamps } = await boot(t, { ...large, qdrant });
  assert.deepEqual(stamps, [{ ...large, dim: 3072 }]);
});

/** Boots and expects it to fail; resolves to what the operator is told. */
async function refusedBoot(t, opts) {
  const told = [];
  t.mock.method(console, 'error', (...args) => told.push(args.map(String).join(' ')));
  const log = getLogger();
  t.mock.method(log, 'fatal', (fields, msg) => told.push(`${fields.code} ${msg}`));
  let tries = 0;
  const { qdrant } = opts;
  const counted = { ...qdrant, handle: (method, pathname, body) => {
    if (method === 'PUT' && pathname === '/collections/memories') tries += 1;
    return qdrant.handle(method, pathname, body);
  } };
  await assert.rejects(() => boot(t, { ...opts, qdrant: counted }));
  return { fatal: told.filter((line) => /FATAL|EMBEDDING_STAMP_MISMATCH/.test(line)), tries };
}

// The collection of the old model has another size, so mem0 itself refuses it before the stamp
// guard gets to run. The operator must still get the guard's message, not "Qdrant unreachable".
test('a switch from the small to the large model is refused with the way out, and nothing is written', async (t) => {
  const { qdrant } = await boot(t, { provider: 'openai', model: 'text-embedding-3-small' });
  const points = JSON.stringify([...qdrant.collections.get('memories').points.values()]);
  const { fatal, tries } = await refusedBoot(t, { provider: 'openai', model: 'text-embedding-3-large', qdrant });
  assert.equal(fatal.length, 1, fatal.join('\n'));
  assert.match(fatal[0], /EMBEDDING_STAMP_MISMATCH.*text-embedding-3-small dim=1536.*text-embedding-3-large dim=3072.*um-cli reindex --confirm/);
  assert.ok(tries <= 2, `a wrong size is no outage, yet boot tried ${tries} times`);
  assert.equal(JSON.stringify([...qdrant.collections.get('memories').points.values()]), points);
});

// Versions before this fix left one behind: the collection was made, then the stamp was refused.
test('an unstamped collection of another size is refused at once, naming both sizes', async (t) => {
  const qdrant = fakeQdrant();
  qdrant.collections.set('memories', { size: 1536, points: new Map() });
  const { fatal, tries } = await refusedBoot(t, { provider: 'openai', model: 'text-embedding-3-large', qdrant });
  assert.equal(fatal.length, 1, fatal.join('\n'));
  assert.match(fatal[0], /Expected: 3072, got: 1536.*UM_EMBEDDING_MODEL.*QDRANT_COLLECTION/);
  assert.doesNotMatch(fatal[0], /unreachable/);
  assert.ok(tries <= 2, `a wrong size is no outage, yet boot tried ${tries} times`);
  assert.equal(qdrant.collections.get('memories').points.size, 0);
});
