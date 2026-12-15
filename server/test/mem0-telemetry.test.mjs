/**
 * The README promises no telemetry. mem0 sends usage events to PostHog unless
 * MEM0_TELEMETRY is "false" when the package loads, so lib/mem0.mjs sets that first.
 *
 * These tests load the REAL mem0 package with fetch stubbed, so nothing leaves the machine
 * and no key is needed. They compare every request with the hosts UM means to call instead
 * of looking for PostHog by name: a mem0 bump that reports somewhere else fails too.
 *
 * Google is the provider because its SDK uses fetch (see provider/google-wire.test.mjs); the
 * OpenAI client bundled with mem0 does not, so its requests would pass the stub and go out.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { tempDir } from './helpers/tmpdir.mjs';

const GOOGLE = 'generativelanguage.googleapis.com';
const QDRANT = 'qdrant.test';
const EXPECTED_HOSTS = new Set([GOOGLE, QDRANT]);
const POSTHOG = 'us.i.posthog.com';
const VAR = 'MEM0_TELEMETRY';

// The default under test applies to an operator who set nothing.
delete process.env[VAR];
// mem0 sends most events for one call in ten; send them all, so that no test passes by luck.
process.env.MEM0_TELEMETRY_SAMPLE_RATE = '1';
process.env.UM_EMBEDDING_PROVIDER = 'google';
process.env.UM_FACTS_PROVIDER = 'google';
process.env.UM_GOOGLE_API_KEY = 'AIza-test-1234567890abcdef';
process.env.QDRANT_HOST = QDRANT;
// Skips only the embedding-stamp write at boot; mem0 itself is not mocked by it.
process.env.UM_TEST_MOCK_SDK = '1';
delete process.env.UM_EMBEDDING_MODEL;
delete process.env.UM_FACTS_MODEL;

const json = (body) =>
  new Response(JSON.stringify(body), { status: 200, headers: { 'content-type': 'application/json' } });

function qdrantAnswer(method, pathname) {
  if (pathname === '/') return json({ title: 'qdrant', version: '1.18.0' });
  const point = { id: '00000000-0000-4000-8000-000000000001', score: 0.9, payload: { data: 'a fact', user_id: 'u' } };
  let result = true;
  if (pathname.endsWith('/points/scroll')) result = { points: [], next_page_offset: null };
  else if (pathname.endsWith('/points/query')) result = { points: [] };
  else if (pathname.endsWith('/points/search')) result = [point];
  else if (pathname.endsWith('/points') && method === 'POST') result = [point];
  else if (pathname.includes('/points')) result = { operation_id: 1, status: 'completed' };
  else if (method === 'GET') {
    result = { config: { params: { vectors: { size: 3072, distance: 'Cosine' } } }, payload_schema: {} };
  }
  return json({ result, status: 'ok', time: 0 });
}

// Replaces fetch for one test; returns the requests made so far as { host, event }.
function recordRequests(t) {
  const requests = [];
  t.mock.method(globalThis, 'fetch', async (input, init = {}) => {
    const url = new URL(typeof input === 'string' ? input : input?.url ?? input);
    const method = init.method ?? input?.method ?? 'GET';
    const event = url.hostname === POSTHOG ? JSON.parse(init.body).event ?? url.pathname : undefined;
    requests.push({ host: url.hostname, event });
    if (url.hostname === GOOGLE) return json({ embeddings: [{ values: Array(3072).fill(0.1) }] });
    if (url.hostname === QDRANT) return qdrantAnswer(method, url.pathname);
    return json({});
  });
  return requests;
}

// mem0 keeps its install id in ~/.mem0; keep the test out of the real home folder.
function useTempHome(t) {
  const dir = tempDir('um-mem0-telemetry-');
  const before = { MEM0_DIR: process.env.MEM0_DIR, MEM0_HISTORY_DB_PATH: process.env.MEM0_HISTORY_DB_PATH };
  process.env.MEM0_DIR = dir;
  process.env.MEM0_HISTORY_DB_PATH = `${dir}/history.db`;
  t.after(() => {
    for (const [name, value] of Object.entries(before)) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  });
}

// Builds a Memory the way the server does and calls every mem0 method that reports usage.
async function useEveryReportingMethod(Memory) {
  const { getEmbedderConfig } = await import('../lib/embed.mjs');
  const { getFactsLlmConfig } = await import('../lib/facts.mjs');
  const memory = new Memory({
    version: 'v1.1',
    embedder: getEmbedderConfig(process.env),
    llm: getFactsLlmConfig(process.env),
    vectorStore: { provider: 'qdrant', config: { host: QDRANT, port: 6333, collectionName: 'memories' } },
    historyDbPath: ':memory:',
  });
  const filters = { user_id: 'u' };
  const id = '00000000-0000-4000-8000-000000000001';
  await memory.add('a fact', { userId: 'u', infer: false });
  await memory.search('a fact', { filters });
  await memory.getAll({ filters });
  await memory.update(id, 'a newer fact');
  await memory.delete(id);
  await memory.deleteAll({ userId: 'u' });
  await memory.reset();
}

const unexpected = (requests) => requests.filter(({ host }) => !EXPECTED_HOSTS.has(host));

test('the server boots without sending usage data anywhere', async (t) => {
  useTempHome(t);
  const requests = recordRequests(t);
  const { initMemory } = await import('../mem0-mcp-http.mjs');
  await initMemory();
  assert.ok(requests.some(({ host }) => host === QDRANT), 'boot no longer reaches Qdrant; update this test');
  assert.deepEqual(unexpected(requests), []);
});

test('init, add, search and the other mem0 calls send no usage data', async (t) => {
  useTempHome(t);
  const requests = recordRequests(t);
  const { Memory } = await import('../lib/mem0.mjs');
  await useEveryReportingMethod(Memory);
  assert.deepEqual(unexpected(requests), []);
});

// Without this, the two tests above would stay green if mem0 stopped calling fetch (or the
// recorder broke), and they would prove nothing.
test('the recorder sees mem0 usage events when telemetry is on (positive control)', async (t) => {
  useTempHome(t);
  const before = process.env[VAR];
  process.env[VAR] = 'true';
  t.after(() => {
    if (before === undefined) delete process.env[VAR];
    else process.env[VAR] = before;
  });
  const requests = recordRequests(t);
  // The query string makes Node load a second copy of mem0, which reads the variable again.
  const { Memory } = await import(`${import.meta.resolve('mem0ai/oss')}?telemetry-on`);
  await useEveryReportingMethod(Memory);
  const events = new Set(unexpected(requests).map(({ event }) => event));
  for (const name of ['init', 'add', 'search', 'get_all', 'update', 'delete', 'delete_all', 'reset']) {
    assert.ok(events.has(`mem0.${name}`), `no mem0.${name} event seen; got ${[...events].join(', ')}`);
  }
});

// [what the operator exported, what mem0 must see]. Telemetry is opt-in: only "true" turns it
// on. mem0 alone would read "0" and "off" as on.
for (const [exported, seen] of [
  [undefined, 'false'],
  ['', 'false'],
  ['false', 'false'],
  ['0', 'false'],
  ['off', 'false'],
  ['true', 'true'],
  ['True', 'True'],
]) {
  test(`${VAR}=${exported ?? '(unset)'} reaches mem0 as ${seen}`, async (t) => {
    const before = process.env[VAR];
    t.after(() => {
      if (before === undefined) delete process.env[VAR];
      else process.env[VAR] = before;
    });
    if (exported === undefined) delete process.env[VAR];
    else process.env[VAR] = exported;
    await import(`../lib/mem0.mjs?exported=${exported}`);
    assert.equal(process.env[VAR], seen);
  });
}
