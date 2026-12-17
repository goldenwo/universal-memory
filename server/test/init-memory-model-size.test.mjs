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
 * answerOpenAI on a loopback port, for the client bundled with mem0: it does not use fetch, so
 * with fetch alone stubbed its requests would go out to the real API. Both clients read
 * OPENAI_BASE_URL.
 */
async function listenAsOpenAI(t) {
  const server = http.createServer(async (req, res) => {
    let text = '';
    for await (const chunk of req) text += chunk;
    const answer = answerOpenAI(req.url, JSON.parse(text));
    res.writeHead(answer.status, { 'content-type': 'application/json' });
    res.end(await answer.text());
  });
  await new Promise((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  t.after(() => { server.closeAllConnections(); server.close(); });
  return `http://127.0.0.1:${server.address().port}`;
}

/** Boots through initMemory() against the fakes; `use` runs against the booted memory. */
async function boot(t, { provider, model, qdrant = fakeQdrant(), use = () => {} }) {
  const openai = await listenAsOpenAI(t);
  const network = useFakeNetwork(t, {
    qdrant,
    hosts: { [openai]: answerOpenAI, [GOOGLE]: answerGoogle },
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
