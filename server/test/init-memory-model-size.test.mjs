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
import { initMemory } from '../mem0-mcp-http.mjs';
import { umAdd } from '../lib/add.mjs';
import { _setLogStreamForTest } from '../lib/logger.mjs';
import { PRICING } from '../lib/pricing.mjs';
import { GOOGLE, NATIVE_SIZE, answerGoogle, answerOpenAI } from './helpers/fake-embedding-apis.mjs';
import { fakeQdrant, useFakeNetwork } from './helpers/fake-ollama-qdrant.mjs';

/**
 * `answer` on a loopback port, for the client bundled with mem0: it does not use fetch, so
 * with fetch alone stubbed its requests would go out to the real API. Both clients read
 * OPENAI_BASE_URL.
 */
async function listen(t, answer) {
  const server = http.createServer(async (req, res) => {
    let text = '';
    for await (const chunk of req) text += chunk;
    const response = answer(req.url, JSON.parse(text));
    res.writeHead(response.status, { 'content-type': 'application/json' });
    res.end(await response.text());
  });
  await new Promise((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  t.after(() => { server.closeAllConnections(); server.close(); });
  return `http://127.0.0.1:${server.address().port}`;
}

/**
 * Boots through initMemory() against the fakes; `use` runs against the booted memory and `paid`
 * collects the calls that would cost money.
 */
async function boot(t, { provider, model, qdrant = fakeQdrant(), collection = 'memories', use = () => {}, paid = [] }) {
  const counted = (answer) => (pathname, body) => {
    paid.push(pathname);
    return answer(pathname, body);
  };
  const openai = await listen(t, counted(answerOpenAI));
  const network = useFakeNetwork(t, {
    qdrant,
    hosts: { [openai]: counted(answerOpenAI), [GOOGLE]: counted(answerGoogle) },
    env: {
      UM_EMBEDDING_PROVIDER: provider,
      UM_FACTS_PROVIDER: provider,
      UM_EMBEDDING_MODEL: model,
      UM_FACTS_MODEL: undefined,
      QDRANT_COLLECTION: collection,
      UM_OPENAI_API_KEY: 'sk-test-placeholder',
      UM_GOOGLE_API_KEY: 'AIza-test-placeholder',
      OPENAI_BASE_URL: `${openai}/v1`,
    },
  });
  const exitMock = t.mock.method(process, 'exit', (code) => { throw new Error(`process.exit(${code})`); });
  // initMemory waits 2 s between its 30 tries; a boot that fails must not take a minute here.
  const realSetTimeout = globalThis.setTimeout;
  const timeoutMock = t.mock.method(globalThis, 'setTimeout',
    (fn, ms, ...args) => realSetTimeout(fn, ms === 2000 ? 0 : ms, ...args));
  try {
    await use(await initMemory());
    const held = qdrant.collections.get(collection);
    const points = [...held.points.values()];
    return {
      qdrant,
      size: held.size,
      stamps: points.filter((p) => p.payload.id === '_um_embedding_stamp').map((p) => p.payload.stamp),
      memories: points.filter((p) => p.payload.id !== '_um_embedding_stamp'),
    };
  } finally {
    network.restore();
    exitMock.mock.restore();
    timeoutMock.mock.restore();
  }
}

/** The collection as Qdrant holds it: its size and every point. */
const contents = (qdrant) => {
  const { size, points } = qdrant.collections.get('memories');
  return JSON.stringify({ size, points: [...points.values()] });
};

// Every embedding model the pricing table lists, so that a newly listed one is booted here too.
const listed = ['openai', 'google'].flatMap((provider) => Object.entries(PRICING[provider].models)
  .filter(([, entry]) => entry.type === 'embed')
  .map(([model]) => ({ provider, model, dim: NATIVE_SIZE[model] })));

test('the boots below cover the model this file exists for and the sizes of existing collections', () => {
  const dims = Object.fromEntries(listed.map(({ model, dim }) => [model, dim]));
  assert.equal(dims['text-embedding-3-large'], 3072);
  assert.equal(dims['text-embedding-3-small'], 1536);
  assert.equal(dims['gemini-embedding-2'], 3072);
  for (const [model, dim] of Object.entries(dims)) assert.ok(dim, `add what the live API returns for ${model} to NATIVE_SIZE`);
});

for (const { provider, model, dim, stamped = model } of [
  ...listed,
  { provider: 'openai', model: undefined, dim: 1536, stamped: 'text-embedding-3-small' },
]) {
  test(`${provider}/${model ?? '(model unset)'}: the server boots on a ${dim} collection, stamps it, stores a memory and restarts on it`, async (t) => {
    const { qdrant, size, stamps, memories } = await boot(t, {
      provider,
      model,
      use: (memory) => umAdd({ memory, text: 'the deploy runs on Fridays', userId: 'u', infer: false }),
    });
    assert.equal(size, dim);
    assert.deepEqual(stamps, [{ provider, model: stamped, dim }]);
    assert.equal(memories.length, 1);
    assert.equal(memories[0].vector.length, dim);

    // An install that already holds this collection and stamp starts on them as they are.
    const before = contents(qdrant);
    await boot(t, { provider, model, qdrant });
    assert.equal(contents(qdrant), before);
  });
}

for (const provider of ['openai', 'google']) {
  test(`${provider}: a model the pricing table does not list is refused without a paid call`, async (t) => {
    const qdrant = fakeQdrant();
    const paid = [];
    const { fatal } = await refusedBoot(t, { provider, model: 'not-listed', qdrant, paid });
    assert.equal(fatal.length, 1);
    assert.equal(fatal[0].code, 'PRICING_REGISTRY_DIM_MISSING');
    assert.match(fatal[0].msg, new RegExp(`${provider}/not-listed`));
    assert.deepEqual(paid, []);
    assert.equal(qdrant.collections.get('memories').points.size, 0);
  });
}

/** Boots a server that must refuse; resolves to its fatal log lines and how often it opened the collection. */
async function refusedBoot(t, { qdrant, ...opts }) {
  const lines = [];
  _setLogStreamForTest({ write: (line) => { lines.push(line); } });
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
  return { fatal: lines.map((line) => JSON.parse(line)).filter((line) => line.level === 'fatal'), opens };
}

// In the refusals below it is mem0 that finds the wrong size, before the stamp guard runs, and the
// server knows that error by its text alone. `opens` shows it was recognised: if a mem0 release
// rewords it, the boot goes back to 30 tries and these tests fail.
const LARGE = { provider: 'openai', model: 'text-embedding-3-large' };

test('a switch from the small to the large model is refused at once with the way out, and nothing is written', async (t) => {
  const { qdrant } = await boot(t, { provider: 'openai', model: 'text-embedding-3-small' });
  const before = contents(qdrant);
  const { fatal, opens } = await refusedBoot(t, { ...LARGE, qdrant });
  assert.equal(fatal.length, 1);
  assert.equal(fatal[0].code, 'EMBEDDING_STAMP_MISMATCH');
  assert.match(fatal[0].msg, /text-embedding-3-small dim=1536.*text-embedding-3-large dim=3072.*cli\/reindex\.mjs --confirm/);
  assert.ok(opens <= 2, `mem0 opens it once and retries once, not ${opens} times`);
  assert.equal(contents(qdrant), before);
});

// Releases before this fix left an empty one behind: the collection was made, then the stamp refused.
for (const points of [[], [['1', { id: '1', payload: { userId: 'u', data: 'a memory' } }]]]) {
  test(`an unstamped 1536 collection with ${points.length} points is refused for the large model, with both ways out`, async (t) => {
    const qdrant = fakeQdrant();
    qdrant.collections.set('memories', { size: 1536, points: new Map(points) });
    const before = contents(qdrant);
    const { fatal, opens } = await refusedBoot(t, { ...LARGE, qdrant });
    assert.equal(fatal.length, 1);
    assert.equal(fatal[0].code, 'EMBEDDING_SIZE_MISMATCH');
    assert.match(fatal[0].msg, /Expected: 3072, got: 1536.*holds memories.*cli\/reindex\.mjs --confirm.*empty.*QDRANT_COLLECTION/);
    assert.ok(opens <= 2, `mem0 opens it once and retries once, not ${opens} times`);
    assert.equal(contents(qdrant), before);
  });
}

test('a 1536 collection whose stamp already says the large model is refused, and not sent to reindex', async (t) => {
  const qdrant = fakeQdrant();
  const stamp = { id: 's', payload: { id: '_um_embedding_stamp', userId: '_um_system', stamp: { ...LARGE, dim: 3072 } } };
  qdrant.collections.set('memories', { size: 1536, points: new Map([['s', stamp]]) });
  const { fatal } = await refusedBoot(t, { ...LARGE, qdrant });
  assert.equal(fatal.length, 1);
  assert.equal(fatal[0].code, 'EMBEDDING_SIZE_MISMATCH');
  assert.match(fatal[0].msg, /stamp matches.*QDRANT_COLLECTION to a new name/);
  assert.doesNotMatch(fatal[0].msg, /reindex\.mjs/);
});

test('the advised new QDRANT_COLLECTION name starts the large model and leaves the old collection alone', async (t) => {
  const qdrant = fakeQdrant();
  qdrant.collections.set('memories', { size: 1536, points: new Map() });
  const before = contents(qdrant);
  const { size, stamps } = await boot(t, { ...LARGE, qdrant, collection: 'memories_large' });
  assert.equal(size, 3072);
  assert.deepEqual(stamps, [{ ...LARGE, dim: 3072 }]);
  assert.equal(contents(qdrant), before);
});
