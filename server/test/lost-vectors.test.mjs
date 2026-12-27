// server/test/lost-vectors.test.mjs — lib/lost-vectors.mjs, which gives entries whose vector is all
// zeros a vector again. Qdrant 1.13.0 left such entries behind when its data was in a Windows folder.
//
// The Qdrant is the stand-in of the reindex tests, or with UM_QDRANT_INTEGRATION=1 the real one;
// the embedding provider is always a stand-in, reached over HTTP like the real one.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { createServer } from 'node:net';
import { fileURLToPath } from 'node:url';
import { startOllama, startOpenAI, startQdrant, vectorFor } from '../../cli/test/helpers/backends.mjs';
import { embedBatchOf } from '../lib/embed.mjs';
import { restoreLostVectors } from '../lib/lost-vectors.mjs';
import { tempDir } from './helpers/tmpdir.mjs';

const SERVER = fileURLToPath(new URL('../mem0-mcp-http.mjs', import.meta.url));
const MODEL = 'text-embedding-3-small';
const DIM = 1536;
const ZERO = new Array(DIM).fill(0);
const USER = 'op';

let openai;
let qdrant;
const collections = [];
before(async () => {
  openai = await startOpenAI({ [MODEL]: DIM });
  qdrant = await startQdrant();
  Object.assign(process.env, {
    UM_EMBEDDING_PROVIDER: 'openai', UM_EMBEDDING_MODEL: MODEL, OPENAI_API_KEY: 'sk-test-placeholder', OPENAI_BASE_URL: openai.url,
  });
  delete process.env.UM_OPENAI_API_KEY;
  delete process.env.UM_TEST_MOCK_SDK;
});
after(async () => {
  for (const name of collections) await qdrant.call('DELETE', `/collections/${name}`);
  await openai.close();
  await qdrant.close();
});

const lostEntry = (data) => ({ id: randomUUID(), vector: ZERO, payload: { userId: USER, data, hash: `hash of ${data}`, project: 'p' } });

/** A collection with `points`. `run` repairs it and returns what was logged and which texts were embedded. */
async function store(points) {
  const name = `um_lost_${randomUUID().slice(0, 8)}`;
  collections.push(name);
  Object.assign(openai, { before: null, refuse: null });
  qdrant.intercept = null;
  await qdrant.call('PUT', `/collections/${name}`, { vectors: { size: DIM, distance: 'Cosine' }, sparse_vectors: { bm25: { modifier: 'idf' } } }); // as mem0 makes it
  const put = (some) => qdrant.call('PUT', `/collections/${name}/points?wait=true`, { points: some });
  if (points.length) await put(points);
  return {
    name, put,
    remove: (id) => qdrant.call('POST', `/collections/${name}/points/delete?wait=true`, { points: [id] }),
    async run() {
      openai.requests.length = 0;
      const said = [];
      const log = Object.fromEntries(['info', 'warn', 'error'].map((level) => [level, (fields, text) => said.push({ level, ...fields, text })]));
      const memory = { config: { vectorStore: { config: { host: qdrant.host, port: qdrant.port, collectionName: name } } } };
      await restoreLostVectors({ memory, log, retry: { maxRetries: 1, baseDelayMs: 1 } });
      return { said, embedded: openai.requests.flat().sort(), requests: openai.requests.length };
    },
    async entries() {
      const { points: found } = await qdrant.call('POST', `/collections/${name}/points/scroll`, { limit: 1000, with_payload: true, with_vector: true });
      return Object.fromEntries(found.map((p) => [p.id, p]));
    },
  };
}

/** Until the test ends, the provider is `ollama`, which gets one text at a time. */
function useOllama(t, ollama) {
  Object.assign(process.env, { UM_EMBEDDING_PROVIDER: 'ollama', UM_EMBEDDING_MODEL: 'local', OLLAMA_HOST: ollama.url });
  t.after(async () => {
    Object.assign(process.env, { UM_EMBEDDING_PROVIDER: 'openai', UM_EMBEDDING_MODEL: MODEL });
    delete process.env.OLLAMA_HOST;
    await ollama.close();
  });
}

/** Qdrant scales vectors to length 1, so only the direction is compared. */
function assertVectorOf(entry, text) {
  const wanted = vectorFor(text, DIM);
  const dot = (a, b) => a.reduce((sum, x, i) => sum + x * b[i], 0);
  const cosine = dot(entry.vector, wanted) / Math.sqrt(dot(entry.vector, entry.vector) * dot(wanted, wanted));
  assert.ok(cosine > 0.99999, `the vector of ${JSON.stringify(entry.payload.data)} is not that of ${JSON.stringify(text)} (cosine ${cosine})`);
}

test('entries with a zero vector get the vector of their text, and the others are left alone', async () => {
  const lost = Array.from({ length: 130 }, (_, i) => lostEntry(`lost fact number${i}`));
  // Not the vector of its text, so that writing it again would show.
  const good = { ...lostEntry('a good fact'), vector: vectorFor('something else', DIM) };
  const s = await store([...lost, good]);
  const scans = [];
  qdrant.intercept = (method, route, body) => { if (route.endsWith('/points/search')) scans.push(JSON.parse(body)); };
  const { said, embedded, requests } = await s.run();

  const now = await s.entries();
  assert.equal(Object.keys(now).length, 131);
  for (const { id, payload } of lost) {
    assertVectorOf(now[id], payload.data);
    assert.deepEqual(now[id].payload, payload);
  }
  assertVectorOf(now[good.id], 'something else');
  assert.deepEqual(embedded, lost.map((p) => p.payload.data).sort(), 'only what was lost is sent to the provider, once');
  assert.ok(requests <= 4, `${requests} requests for 130 texts`);
  // In a store too small for a search index, as here, every search is exact, and it would not show.
  assert.deepEqual(scans.map((scan) => scan.params), [{ exact: true }, { exact: true }]);

  assert.deepEqual(said.map(({ level, code, count }) => [level, code, count]), [['warn', 'VECTORS_LOST', 130], ['info', 'VECTORS_RESTORED', 130]]);
  assert.deepEqual((await s.run()).said, [], 'the next start has nothing to say');
});

test('a store without lost vectors costs no request to the provider and logs nothing', async () => {
  for (const points of [[], [{ ...lostEntry('fine'), vector: vectorFor('fine', DIM) }]]) {
    assert.deepEqual(await (await store(points)).run(), { said: [], embedded: [], requests: 0 });
  }
});

test('long texts go in several requests, as many as the provider takes at once', async () => {
  const lost = Array.from({ length: 5 }, (_, i) => lostEntry(`long${i} ${'word '.repeat(3000)}`));
  const s = await store(lost);
  const { said } = await s.run();
  assert.equal(said.at(-1).code, 'VECTORS_RESTORED');
  const sizes = openai.requests.map((texts) => Buffer.byteLength(texts.join('')));
  assert.ok(sizes.length > 1 && Math.max(...sizes) <= embedBatchOf().bytes, `requests of ${sizes} bytes`);
});

test('one text that the provider refuses, or no text at all, does not keep the others out of search', async () => {
  const lost = ['one', 'two', 'too long', 'four', 'five'].map(lostEntry);
  const empty = lostEntry('');
  const bare = { id: randomUUID(), vector: ZERO, payload: { userId: USER } };
  const number = lostEntry(7);
  const s = await store([...lost, empty, bare, number]);
  openai.refuse = (texts) => texts.includes('too long');
  const { said } = await s.run();

  const now = await s.entries();
  for (const { id, payload } of lost) {
    if (payload.data === 'too long') assert.deepEqual(now[id].vector, ZERO);
    else assertVectorOf(now[id], payload.data);
  }
  assert.deepEqual(said.map((l) => l.code), ['VECTORS_LOST', 'VECTORS_STILL_LOST']);
  assert.equal(said[1].count, 4);
  assert.deepEqual(said[1].ids.sort(), [lost[2].id, empty.id, bare.id, number.id].sort());
});

test('a text on which the model fails at every start does not keep those behind it out of search', async (t) => {
  const ollama = await startOllama({ local: DIM });
  useOllama(t, ollama);
  const lost = ['one', 'crashes', 'crashes too', 'gives nothing', 'five', 'six'].map(lostEntry);
  ollama.answer = (text) => {
    if (text.startsWith('crashes')) return { status: 500, body: { error: 'the model runner has stopped' } };
    if (text === 'gives nothing') return { status: 200, body: { embedding: [] } };
  };
  const s = await store(lost);
  const { said } = await s.run();
  const now = await s.entries();
  for (const { id, payload } of lost) {
    if (/crashes|nothing/.test(payload.data)) assert.deepEqual(now[id].vector, ZERO);
    else assertVectorOf(now[id], payload.data);
  }
  assert.deepEqual(said.map(({ code, count }) => [code, count]), [['VECTORS_LOST', 6], ['VECTORS_STILL_LOST', 3]]);
});

test('a provider that does not answer: one line says what to run, and the next start goes on', async () => {
  const lost = Array.from({ length: embedBatchOf().texts + 50 }, (_, i) => lostEntry(`fact number${i}`));
  const s = await store(lost);
  openai.before = () => { if (openai.requests.length > 0) throw new Error('down'); };
  const { said } = await s.run();
  assert.deepEqual(said.map((l) => l.code), ['VECTORS_LOST', 'VECTORS_NOT_RESTORED']);
  assert.match(said[1].text, /docker compose restart memory-server/);
  assert.match(said[1].errorMessage, /down/);
  assert.doesNotMatch(said[1].text, /down/, 'the logger removes keys from the fields, not from the text');

  openai.before = null;
  const again = await s.run();
  assert.equal(again.embedded.length, 50, 'what the first start did is not paid for twice');
  assert.equal(again.said.at(-1).code, 'VECTORS_RESTORED');
  const now = await s.entries();
  for (const { id, payload } of lost) assertVectorOf(now[id], payload.data);
});

test('a provider that goes down while a batch is taken apart: what was made until then is kept', async () => {
  const { texts: size } = embedBatchOf();
  const lost = Array.from({ length: size }, (_, i) => lostEntry(`fact number${i}`));
  const s = await store(lost);
  const good = []; // the sizes of the first three parts that go through
  for (let left = size; good.length < 3; left -= good.at(-1)) good.push(Math.ceil(left / 2));
  let refused;
  openai.refuse = (texts) => texts.includes(refused ??= texts.at(-1)); // the last one: all parts before it are good
  openai.before = () => { if (openai.requests.some((texts) => texts.length === good[2])) throw new Error('down'); };
  const { said } = await s.run();
  assert.equal(said.at(-1).code, 'VECTORS_NOT_RESTORED');
  const now = await s.entries();
  assert.equal(lost.filter(({ id }) => now[id].vector.some((x) => x !== 0)).length, good[0] + good[1] + good[2]);
});

test('a provider that is back just after a text failed is not taken for one that works on all but that text', async (t) => {
  const ollama = await startOllama({ local: DIM });
  useOllama(t, ollama);
  const s = await store(['one', 'two', 'three'].map(lostEntry));
  let down = 3; // both tries of the first text, and one more
  ollama.answer = () => (down-- > 0 ? { status: 503, body: { error: 'starting' } } : undefined);
  const { said } = await s.run();
  assert.equal(said.at(-1).code, 'VECTORS_NOT_RESTORED');
});

test('a memory that is changed or deleted while the vectors are made keeps what it got', async () => {
  const [changed, deleted, other] = ['old text', 'soon gone', 'stays'].map(lostEntry);
  const s = await store([changed, deleted, other]);
  const newer = { ...changed, vector: vectorFor('new words', DIM), payload: { ...changed.payload, data: 'new words' } };
  // Between the request to the provider and the write, which is when these take longest to notice.
  let done;
  openai.before = () => { done ??= Promise.all([s.put([newer]), s.remove(deleted.id)]); };
  qdrant.intercept = async () => { await done; };
  const { said } = await s.run();

  const now = await s.entries();
  assert.deepEqual(Object.keys(now).sort(), [changed.id, other.id].sort());
  assertVectorOf(now[changed.id], 'new words');
  assertVectorOf(now[other.id], 'stays');
  assert.equal(said.at(-1).code, 'VECTORS_RESTORED');
});

test('memories deleted at the very moment of the write do not keep the others from their vector', async () => {
  const lost = Array.from({ length: embedBatchOf().texts }, (_, i) => lostEntry(`fact number${i}`)); // one write
  const s = await store(lost);
  const gone = [lost[3].id, lost.at(-1).id];
  qdrant.intercept = async (method, route) => {
    if (method === 'PUT' && route.endsWith('/points/vectors') && gone.length) await s.remove(gone.pop());
  };
  const { said, embedded } = await s.run();
  const now = await s.entries();
  assert.equal(Object.keys(now).length, lost.length - 2);
  for (const { id, payload } of lost) if (now[id]) assertVectorOf(now[id], payload.data);
  assert.equal(said.at(-1).code, 'VECTORS_RESTORED');
  assert.equal(embedded.length, lost.length, 'no text is paid for twice');
});

test('a Qdrant that fails once at the scan, at a read and at a write does not end the repair, and no text is paid for twice', async () => {
  const lost = ['one', 'two', 'three'].map(lostEntry);
  const s = await store(lost);
  const failing = ['search', 'points', 'vectors'];
  qdrant.intercept = (method, route) => {
    const at = failing.indexOf(route.split('/').at(-1));
    if (at < 0) return undefined;
    failing.splice(at, 1);
    return { status: 503, body: { status: { error: 'busy' } } };
  };
  const { said, embedded } = await s.run();
  assert.equal(said.at(-1).code, 'VECTORS_RESTORED');
  assert.deepEqual(failing, []);
  assert.deepEqual(embedded, ['one', 'three', 'two']);
  const now = await s.entries();
  for (const { id, payload } of lost) assertVectorOf(now[id], payload.data);
});

test('a Qdrant that fails never rejects: the server runs on', async () => {
  const s = await store([lostEntry('one')]);
  qdrant.intercept = () => ({ status: 500, body: { status: { error: 'broken' } } });
  const { said } = await s.run();
  qdrant.intercept = null;
  assert.deepEqual(said.map((l) => [l.level, l.code]), [['warn', 'VECTORS_NOT_RESTORED']]);
});

test('a Qdrant that never takes the new vectors, whatever it answers, ends the repair', { timeout: 20_000 }, async () => {
  for (const status of [500, 404]) {
    const s = await store(['one', 'two'].map(lostEntry));
    let writes = 0;
    qdrant.intercept = (method, route) => {
      if (!route.endsWith('/points/vectors')) return undefined;
      // The 200 is for a repair that does not give up by itself: it would keep this process busy for good.
      return ++writes > 20 ? { status: 200, body: { result: {} } } : { status, body: { status: { error: 'No space left on device' } } };
    };
    const { said } = await s.run();
    assert.deepEqual(said.map((l) => l.code), ['VECTORS_LOST', 'VECTORS_NOT_RESTORED'], `status ${status}, ${writes} writes`);
    assert.equal(said[1].errorMessage, 'No space left on device', 'what Qdrant says, not "Internal Server Error"');
  }
});

test('the server repairs its own store after a start, and search finds the memory', { timeout: 60_000 }, async (t) => {
  const lost = lostEntry('the build server lives in the hall cupboard');
  const s = await store([lost]);
  const probe = createServer().listen(0, '127.0.0.1');
  await new Promise((resolve) => probe.once('listening', resolve));
  const { port } = probe.address();
  await new Promise((resolve) => probe.close(resolve));
  const dir = tempDir('um-lost-vectors-');
  const server = spawn(process.execPath, [SERVER], {
    stdio: ['ignore', 'pipe', 'pipe'],
    env: {
      PATH: process.env.PATH, MEM0_USER_ID: USER, MEM0_MCP_PORT: String(port), MEM0_HISTORY_DB_PATH: path.join(dir, 'history.db'), UM_VAULT_DIR: dir,
      UM_AUTH_TOKEN: 'test-token', UM_EMBEDDING_MODEL: MODEL, OPENAI_API_KEY: 'sk-test-placeholder', OPENAI_BASE_URL: openai.url,
      QDRANT_HOST: qdrant.host, QDRANT_PORT: String(qdrant.port), QDRANT_COLLECTION: s.name,
    },
  });
  let said = '';
  for (const out of [server.stdout, server.stderr]) out.on('data', (text) => { said += text; });
  t.after(async () => { server.kill(); if (server.exitCode === null) await new Promise((resolve) => server.once('exit', resolve)); });
  while (!said.includes('VECTORS_RESTORED')) {
    assert.equal(server.exitCode, null, said);
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
  assertVectorOf((await s.entries())[lost.id], lost.payload.data);
  const reply = await fetch(`http://127.0.0.1:${port}/api/search?q=${encodeURIComponent('hall cupboard')}`, { headers: { authorization: 'Bearer test-token' } });
  const body = await reply.text();
  // It is the only entry, so it is in the reply with a zero vector too, but with the score 0.
  assert.ok(JSON.parse(body).results?.find((r) => r.id === lost.id)?.score > 0, `${reply.status} ${body}`);
});
