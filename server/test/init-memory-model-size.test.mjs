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
import { getLogger } from '../lib/logger.mjs';
import { GOOGLE, answerGoogle, answerOpenAI } from './helpers/fake-embedding-apis.mjs';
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
async function boot(t, { provider, model, qdrant = fakeQdrant(), use = () => {}, paid = [] }) {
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
    const held = qdrant.collections.get('memories');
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

for (const { provider, model, dim, stamped = model } of [
  { provider: 'openai', model: 'text-embedding-3-large', dim: 3072 },
  // What existing collections use: this size must never move.
  { provider: 'openai', model: 'text-embedding-3-small', dim: 1536 },
  { provider: 'openai', model: undefined, dim: 1536, stamped: 'text-embedding-3-small' },
  { provider: 'google', model: 'gemini-embedding-2', dim: 3072 },
  { provider: 'google', model: 'text-embedding-004', dim: 768 },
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
    assert.equal(fatal.length, 1, fatal.join('\n'));
    assert.match(fatal[0], new RegExp(`PRICING_REGISTRY_DIM_MISSING.*${provider}/not-listed`));
    assert.deepEqual(paid, []);
    assert.equal(qdrant.collections.get('memories').points.size, 0);
  });
}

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
  const before = contents(qdrant);
  const { fatal, tries } = await refusedBoot(t, { provider: 'openai', model: 'text-embedding-3-large', qdrant });
  assert.equal(fatal.length, 1, fatal.join('\n'));
  assert.match(fatal[0], /EMBEDDING_STAMP_MISMATCH.*text-embedding-3-small dim=1536.*text-embedding-3-large dim=3072.*um-cli reindex --confirm/);
  assert.ok(tries <= 2, `a wrong size is no outage, yet boot tried ${tries} times`);
  assert.equal(contents(qdrant), before);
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
