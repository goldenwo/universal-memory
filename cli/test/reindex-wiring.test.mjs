/**
 * `node cli/reindex.mjs` run as an operator runs it: a child process, the real runReindex wiring,
 * real HTTP to Qdrant and to the embedding model (see helpers/backends.mjs).
 *
 * Why this file exists: every phase had tests, each with an injected stub, and the one end-to-end
 * test needs paid keys. So nothing noticed that the tool could not finish for any provider: it
 * could not import its own dependencies from cli/, it refused every stored fact, it stored the
 * mem0 config (API key included) as the embedding stamp, and Qdrant refused its alias because a
 * standard install has a collection of that name.
 */

import test, { after, before } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import http from 'node:http';
import { randomBytes, randomUUID } from 'node:crypto';
import { existsSync } from 'node:fs';
import { createServer } from 'node:net';
import { mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { tempDir } from '../../server/test/helpers/tmpdir.mjs';
import { umAdd } from '../../server/lib/add.mjs';
import { writeStamp } from '../../server/lib/embedding-stamp.mjs';
import { parseFrontmatter } from '../../server/lib/frontmatter.mjs';
import { indexRecord } from '../../server/lib/index-record.mjs';
import { startOllama, startOpenAI, startQdrant, vectorFor } from './helpers/backends.mjs';

const REPO = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const CLI = path.join(REPO, 'cli', 'reindex.mjs');
const MODELS = { 'nomic-embed-text': 768, 'all-minilm': 384, 'mxbai-embed-large': 1024 };
const USER = 'op';
// A provider that takes several texts in one request; Ollama gets one at a time.
const OPENAI_MODEL = 'text-embedding-3-small';
const SIZES = { ...MODELS, [OPENAI_MODEL]: 1536 };
// The provider key in every environment the CLI gets: it must never reach Qdrant or the checkpoint.
const KEY = 'your-api-key-must-not-be-stored';
const DOCS = {
  'ocean-tides': ['Why tides rise', 'The moon pulls the sea.'],
  'bread-oven': ['Baking bread', 'Steam the loaf in a hot oven.'],
};
const FACTS = ['The build server lives in the hall cupboard.', 'Deploys happen on Tuesday mornings.'];
const STAMP_ID = '_um_embedding_stamp';
// What versions up to 1.32.1 stored as the stamp: their whole mem0 setup.
const DAMAGED_STAMP = { memory: { config: { embedder: { config: { apiKey: KEY } } } } };
const LATER = '11111111-1111-4111-8111-111111111111'; // the id of a point written during a test

let ollama;
let openai;
let qdrant;
const names = [];
let closedPort; // where the server of these installs would be, if it ran
before(async () => {
  closedPort = await freePort();
  process.env.MEM0_HISTORY_DB_PATH = path.join(tempDir('um-reindex-counters-'), 'history.db');
  ollama = await startOllama(MODELS);
  openai = await startOpenAI(SIZES);
  qdrant = await startQdrant();
});
after(async () => {
  for (const { name } of (await qdrant.call('GET', '/collections')).collections) {
    if (names.some((n) => name.startsWith(n))) await qdrant.call('DELETE', `/collections/${name}`);
  }
  await ollama.close();
  await openai.close();
  await qdrant.close();
});

const points = async (collection) => {
  const r = await qdrant.call('POST', `/collections/${collection}/points/scroll`, { limit: 1000, with_payload: true, with_vector: true });
  return r.points.sort((a, b) => (a.id < b.id ? -1 : 1));
};
const collectionsOf = async (name) =>
  (await qdrant.call('GET', '/collections')).collections.map((c) => c.name).filter((n) => n.startsWith(name)).sort();
const aliasTarget = async (name) =>
  (await qdrant.call('GET', '/aliases')).aliases.find((a) => a.alias_name === name)?.collection_name;
const sizeOf = async (name) => (await qdrant.call('GET', `/collections/${name}`)).config.params.vectors.size;
const createCollection = (name, size) =>
  qdrant.call('PUT', `/collections/${name}`, { vectors: { size, distance: 'Cosine' }, sparse_vectors: { bm25: { modifier: 'idf' } } });
const stampsIn = (found) => found.filter((p) => p.payload.id === STAMP_ID).map((p) => p.payload.stamp);
const entriesIn = (found) => found.filter((p) => p.payload.id !== STAMP_ID);

/** An install as the server leaves it: a plain collection under the public name, and a vault. */
async function install({ facts = FACTS, model = 'nomic-embed-text', stamped = true } = {}) {
  const name = `um_reindex_${randomBytes(4).toString('hex')}`;
  names.push(name);
  qdrant.intercept = null;
  const vaultDir = tempDir('um-reindex-vault-');
  const size = MODELS[model];
  await createCollection(name, size);
  const common = {
    memory: { config: { vectorStore: { config: { host: qdrant.host, port: qdrant.port, collectionName: name } } } },
    _embedProviderOverride: { embed: async (text) => ({ vector: vectorFor(text, size), usage: {} }) },
  };
  if (stamped) await writeStamp({ ...common, collection: name, stamp: { provider: 'ollama', model, dim: size } });
  await mkdir(path.join(vaultDir, 'authored'), { recursive: true });
  for (const [id, [title, body]] of Object.entries(DOCS)) {
    const text = `---\ntype: note\nid: ${id}\ntitle: ${title}\nvalid_from: 2026-01-02\n---\n\n${body}\n`;
    await writeFile(path.join(vaultDir, 'authored', `${id}.md`), text);
    const rec = indexRecord(parseFrontmatter(text));
    await umAdd({ ...common, text: rec.text, metadata: rec.metadata, userId: USER, infer: false, _systemMigration: true });
  }
  // As memory_add stores one: the server adds its own fields (surfaces, dedupCount, status, ...).
  for (const text of facts) await umAdd({ ...common, text, metadata: { project: 'p' }, userId: USER, infer: false, surface: 'mcp' });
  const before = await points(name);
  assert.equal(before.length, (stamped ? 1 : 0) + Object.keys(DOCS).length + facts.length, 'the seed is complete');
  return { name, vaultDir, before, checkpoint: path.join(vaultDir, 'checkpoint.json') };
}

const envOf = (inst, model) => ({
  ...process.env,
  UM_EMBEDDING_PROVIDER: 'ollama',
  UM_EMBEDDING_MODEL: model,
  OLLAMA_HOST: ollama.url,
  GOOGLE_API_KEY: KEY,
  UM_FACTS_PROVIDER: 'google',
  QDRANT_HOST: qdrant.host,
  QDRANT_PORT: String(qdrant.port),
  QDRANT_COLLECTION: inst.name,
  MEM0_USER_ID: USER,
  UM_VAULT_DIR: inst.vaultDir,
  MEM0_MCP_PORT: String(closedPort),
});

/**
 * A port nothing listens on, below those the system gives out itself (from 32768 on Linux, 49152
 * on Windows and macOS). One of those may not stay free: other test files run at the same time
 * and let the system choose the ports of their servers.
 */
async function freePort() {
  for (;;) {
    const port = 20000 + Math.floor(Math.random() * 12000);
    const free = await new Promise((resolve, reject) => {
      const s = createServer().listen(port, '127.0.0.1', () => s.close(() => resolve(true)));
      s.once('error', (e) => (e.code === 'EADDRINUSE' || e.code === 'EACCES' ? resolve(false) : reject(e)));
    });
    if (free) return port;
  }
}

/** Runs the CLI from a folder that is not the repo; resolves to its exit code and output. */
async function reindex(inst, { model = 'all-minilm', flags = [], env = {} } = {}) {
  const child = spawn(process.execPath, [CLI, '--confirm', '--checkpoint-path', inst.checkpoint, ...flags], {
    cwd: inst.vaultDir,
    env: { ...envOf(inst, model), ...env },
  });
  openai.client = child.pid;
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  child.stderr.on('data', (d) => { out += d; });
  const code = await new Promise((r) => child.on('close', r));
  return { code, out };
}

/** The rebuilt collection is live under the public name and holds every entry once. */
async function assertMigrated(inst, { provider = 'ollama', model = 'all-minilm', facts = FACTS } = {}) {
  const target = await aliasTarget(inst.name);
  assert.ok(target, 'the public name is an alias now');
  assert.equal(await aliasTarget(`${inst.name}_set_aside`), undefined, 'the mark on the copy is gone');
  assert.equal(await sizeOf(inst.name), SIZES[model]);
  const now = await points(inst.name);
  assert.deepEqual(stampsIn(now), [{ provider, model, dim: SIZES[model] }], 'one stamp, holding the model and nothing else');
  const entries = entriesIn(now);
  assert.deepEqual(entries.map((p) => p.payload.id).filter(Boolean).sort(), Object.keys(DOCS).sort(), 'each doc once');
  assert.equal(entries.length, Object.keys(DOCS).length + facts.length);
  for (const fact of inst.before.filter((p) => facts.includes(p.payload.data))) {
    const rebuilt = entries.find((p) => p.id === fact.id);
    assert.deepEqual(rebuilt?.payload, fact.payload, 'a fact keeps its id and everything stored with it');
    assert.equal(rebuilt.vector.length, SIZES[model]);
  }
  return target;
}

/** Same ids, payloads and vectors. Qdrant normalises a vector it stores, so a copy can differ in the last digit. */
function assertSamePoints(actual, expected, message) {
  const bare = (list) => list.map(({ id, payload }) => ({ id, payload }));
  assert.deepEqual(bare(actual), bare(expected), message);
  actual.forEach(({ vector }, i) => {
    assert.equal(vector.length, expected[i].vector.length);
    assert.ok(vector.every((v, j) => Math.abs(v - expected[i].vector[j]) < 1e-6), message);
  });
}

const savedCopy = async (inst) => (await collectionsOf(inst.name)).find((n) => n.includes('_before_reindex_'));

test('first reindex on a standard install, where the public name is a collection', async () => {
  const inst = await install();
  // mem0 keeps this beside the collection, empty, once the server has deleted anything.
  await createCollection(`${inst.name}_entities`, 768);
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  const target = await assertMigrated(inst);
  assert.match(out, /Verify: matches=true \(expected=4, actual=4\)/);

  const saved = await savedCopy(inst);
  assert.deepEqual(await collectionsOf(inst.name), [target, saved].sort(), 'the new collection and the old one, nothing of the old size beside them');
  assertSamePoints(await points(saved), inst.before, 'the old collection is kept whole, vectors included');
  assert.ok(out.includes(saved), 'the report says where the old collection is');
});

test('the API key of a paid provider is not stored in Qdrant or the checkpoint', async () => {
  const inst = await install();
  const env = { UM_EMBEDDING_PROVIDER: 'google', UM_TEST_MOCK_SDK: '1' };
  const { code, out } = await reindex(inst, { model: 'gemini-embedding-2', env });
  assert.equal(code, 0, out);
  const now = await points(inst.name);
  assert.deepEqual(stampsIn(now), [{ provider: 'google', model: 'gemini-embedding-2', dim: 3072 }]);
  for (const name of await collectionsOf(inst.name)) assert.doesNotMatch(JSON.stringify(await points(name)), /apiKey|must-not-be-stored/);
  assert.doesNotMatch(await readFile(`${inst.checkpoint}.archive.json`, 'utf8'), /must-not-be-stored/);
});

test('an install larger than one copy batch is moved whole', async () => {
  const facts = Array.from({ length: 130 }, (_, i) => `Item ${i} is on shelf ${i * 7 + 1000}.`);
  const inst = await install({ facts });
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  await assertMigrated(inst, { facts });
  assertSamePoints(await points(await savedCopy(inst)), inst.before);
});

test('second reindex, where the public name is already an alias: the alias moves and both collections stay', async () => {
  const inst = await install();
  assert.equal((await reindex(inst)).code, 0);
  const first = await aliasTarget(inst.name);
  const { code, out } = await reindex(inst, { model: 'mxbai-embed-large' });
  assert.equal(code, 0, out);
  const second = await assertMigrated(inst, { model: 'mxbai-embed-large' });
  assert.notEqual(second, first);
  assert.ok((await collectionsOf(inst.name)).includes(first), 'the previous collection is kept');
  assert.ok(out.includes(first), 'and the report names it');
  assert.equal((await collectionsOf(inst.name)).filter((n) => n.includes('_before_reindex_')).length, 1, 'no copy is made when an alias can simply move');
});

/** Starts the real server on the install; resolves once it answers or has exited. */
async function startServer(inst, model) {
  const port = await freePort();
  const child = spawn(process.execPath, ['mem0-mcp-http.mjs'], {
    cwd: path.join(REPO, 'server'),
    env: {
      ...envOf(inst, model), UM_FACTS_PROVIDER: 'ollama', UM_SUMMARIZER_PROVIDER: 'ollama', UM_LANE_CLASSIFIER_ENABLED: 'false', MEM0_MCP_PORT: String(port),
    },
  });
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  child.stderr.on('data', (d) => { out += d; });
  const exited = new Promise((r) => child.on('close', r));
  const answers = async () => {
    for (;;) {
      if (child.exitCode !== null) return 'exited';
      const r = await fetch(`http://127.0.0.1:${port}/health`).catch(() => null);
      if (r?.ok) return 'up';
      await new Promise((r2) => setTimeout(r2, 100));
    }
  };
  const status = await answers();
  return {
    status,
    out: () => out,
    stop: async () => { child.kill('SIGKILL'); await exited; },
    search: async (query) => {
      const r = await fetch(`http://127.0.0.1:${port}/api/search`, {
        method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ query, limit: 1, full: true }),
      });
      return JSON.stringify(await r.json());
    },
  };
}

test('the server refuses the old collection and says to reindex, then boots on the result and finds a doc and a fact', async () => {
  const inst = await install();
  const refused = await startServer(inst, 'all-minilm');
  await refused.stop();
  assert.equal(refused.status, 'exited', refused.out());
  assert.match(refused.out(), /Embedding stamp mismatch.*cli\/reindex\.mjs --confirm/);

  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);

  const server = await startServer(inst, 'all-minilm');
  try {
    assert.equal(server.status, 'up', server.out());
    assert.match(await server.search('the moon pulls the sea'), /ocean-tides/);
    assert.match(await server.search('build server hall cupboard'), /hall cupboard/);
  } finally {
    await server.stop();
  }
  await assertMigrated(inst);
});

const stopped = () => ({ status: 503, body: { status: { error: 'qdrant stopped' } } });
/** Fails the first request that `matches(method, path, body)`. */
const failOnce = (matches) => {
  let failed = false;
  qdrant.intercept = async (...request) => {
    if (failed || !matches(...request)) return undefined;
    failed = true;
    return stopped();
  };
};

// The one moment without a collection or an alias under the public name.
const breakFirstAlias = (instead) => {
  let broken = false;
  qdrant.intercept = async (method, url, body) => {
    if (broken || method !== 'POST' || url !== '/collections/aliases') return undefined;
    // Not the mark on the copy, which is set before the original goes.
    if (JSON.parse(body).actions.some((a) => a.create_alias?.alias_name.endsWith('_set_aside'))) return undefined;
    broken = true;
    return instead(body);
  };
};

test('a run that dies after removing the old collection loses nothing, and --resume finishes it', async () => {
  const inst = await install();
  breakFirstAlias(stopped);
  const { code, out } = await reindex(inst);
  assert.equal(code, 1);
  assert.equal((await collectionsOf(inst.name)).includes(inst.name), false, 'this is the gap: no collection, no alias');
  const saved = await savedCopy(inst);
  assertSamePoints(await points(saved), inst.before);
  assert.ok(out.includes(saved) && /--resume/.test(out), `the message says where the entries are and what to run: ${out}`);

  const again = await reindex(inst);
  assert.equal(again.code, 1, 'a fresh run has nothing to read and must not guess');
  assert.match(again.out, /does not exist.*--resume/s);

  const resumed = await reindex(inst, { flags: ['--resume'] });
  assert.equal(resumed.code, 0, resumed.out);
  await assertMigrated(inst);
  assertSamePoints(await points(saved), inst.before);
  assert.ok(resumed.out.includes(saved), 'the report still names the old collection');
});

// Only UM's stamp in it, as a server leaves a collection it has just created.
async function serverCreatesCollection(inst, model) {
  await createCollection(inst.name, MODELS[model]);
  await putPoint(inst.name, { id: 1, vector: vectorFor('stamp', MODELS[model]), payload: { id: STAMP_ID, userId: '_um_system', createdAt: new Date().toISOString(), stamp: { provider: 'ollama', model, dim: MODELS[model] } } });
}
const putPoint = (collection, point) => qdrant.call('PUT', `/collections/${collection}/points?wait=true`, { points: [point] });
const storedLater = (model) => ({ id: LATER, vector: vectorFor('a later fact', MODELS[model]), payload: { data: 'a later fact', userId: USER, hash: 'h', surfaces: ['mcp'] } });

for (const [model, stamped] of [['nomic-embed-text', true], ['all-minilm', true], ['nomic-embed-text', false]]) {
  test(`after a server on ${model} filled the gap with an empty collection, a fresh run is refused and --resume finishes${stamped ? '' : ' (an original that was never stamped)'}`, async () => {
    const inst = await install({ stamped });
    breakFirstAlias(stopped);
    assert.equal((await reindex(inst)).code, 1);
    await serverCreatesCollection(inst, model);
    const saved = await savedCopy(inst);

    const fresh = await reindex(inst);
    assert.equal(fresh.code, 1, `it would rebuild from the empty collection: ${fresh.out}`);
    assert.ok(fresh.out.includes(saved) && /--resume/.test(fresh.out), fresh.out);

    const resumed = await reindex(inst, { flags: ['--resume'] });
    assert.equal(resumed.code, 0, resumed.out);
    await assertMigrated(inst);
    assertSamePoints(await points(saved), inst.before);
  });
}

test('an install without any entry that stopped in the gap is finished by --resume, after a server filled it', async () => {
  const inst = await install({ facts: [] });
  await qdrant.call('POST', `/collections/${inst.name}/points/delete?wait=true`, { points: entriesIn(inst.before).map((p) => p.id) });
  await rm(path.join(inst.vaultDir, 'authored'), { recursive: true });
  breakFirstAlias(stopped);
  assert.equal((await reindex(inst)).code, 1);
  await serverCreatesCollection(inst, 'all-minilm');
  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 0, out);
  assert.equal(await sizeOf(inst.name), MODELS['all-minilm']);
  assert.equal((await points(await savedCopy(inst))).length, 1, 'the copy holds the stamp of the original only');
});

test('entries written to the collection a server created in the gap are never dropped', async () => {
  const inst = await install();
  breakFirstAlias(stopped);
  assert.equal((await reindex(inst)).code, 1);
  await serverCreatesCollection(inst, 'all-minilm');
  await putPoint(inst.name, storedLater('all-minilm'));
  const saved = await savedCopy(inst);
  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 1);
  assert.ok(out.includes(saved) && /1 entries were written/.test(out), out);
  assert.ok((await points(inst.name)).some((p) => p.id === LATER), 'still there');
  assertSamePoints(await points(saved), inst.before);
});

test('entries stored between a paused run and --resume are not left behind: the run starts over', async () => {
  const inst = await install();
  failOnce((method, url, body) => method === 'PUT' && url.endsWith('/points') && body.includes(FACTS[1]));
  assert.equal((await reindex(inst)).code, 1);
  await putPoint(inst.name, storedLater('nomic-embed-text'));
  const paused = await readFile(inst.checkpoint, 'utf8');

  const resumed = await reindex(inst, { flags: ['--resume'] });
  assert.equal(resumed.code, 1, 'it would finish without the new fact');
  assert.match(resumed.out, /changed.*without --resume/s);
  assert.equal(await readFile(inst.checkpoint, 'utf8'), paused, 'refused before anything more is embedded');
  assert.equal(await aliasTarget(inst.name), undefined);

  const fresh = await reindex(inst);
  assert.equal(fresh.code, 0, fresh.out);
  const now = entriesIn(await points(inst.name));
  assert.equal(now.length, 5);
  assert.ok(now.some((p) => p.payload.data === 'a later fact'));
});

test('a write that lands while the old collection is being copied stops the run, with that collection in place', async () => {
  const inst = await install();
  const doc = inst.before.find((p) => p.payload.id === 'ocean-tides');
  let written = false;
  qdrant.intercept = async (method, url) => {
    if (written || method !== 'PUT' || !/_before_reindex_\d+\/points$/.test(url)) return undefined;
    written = true;
    // The server re-indexes a doc: one point goes, one with a new id comes, so the count is the same.
    await qdrant.call('POST', `/collections/${inst.name}/points/delete?wait=true`, { points: [doc.id] });
    await putPoint(inst.name, { ...doc, id: LATER });
    return undefined;
  };
  const { code, out } = await reindex(inst);
  assert.equal(written, true);
  assert.equal(code, 1);
  assert.match(out, /changed.*server/s);
  for (const left of (await collectionsOf(inst.name)).filter((n) => n !== inst.name)) assert.ok(out.includes(left), `it names ${left}, which nothing uses: ${out}`);
  assert.equal(await aliasTarget(inst.name), undefined);
  assert.ok((await points(inst.name)).some((p) => p.id === LATER), 'the new point is still in use');
});

for (const stamped of [true, false]) test(`the copy a refused run left behind is not taken for an interrupted move, however much was stored since${stamped ? '' : ' (an original that was never stamped)'}`, async () => {
  const inst = await install({ stamped });
  let written = false;
  qdrant.intercept = async (method, url) => {
    if (written || method !== 'PUT' || !/_before_reindex_\d+\/points$/.test(url)) return undefined;
    written = true;
    await putPoint(inst.name, storedLater('nomic-embed-text'));
    return undefined;
  };
  assert.equal((await reindex(inst)).code, 1);
  // Days of use: both docs re-indexed (a new id each time), one fact forgotten. One of the copy's four ids is left.
  const gone = inst.before.filter((p) => p.payload.type === 'note' || p.payload.data === FACTS[0]);
  await qdrant.call('POST', `/collections/${inst.name}/points/delete?wait=true`, { points: gone.map((p) => p.id) });
  for (const doc of gone.filter((p) => p.payload.type === 'note')) await putPoint(inst.name, { ...doc, id: randomUUID() });

  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  assert.deepEqual(entriesIn(await points(inst.name)).map((p) => p.payload.data).filter((d) => [...FACTS, 'a later fact'].includes(d)).sort(),
    [FACTS[1], 'a later fact'].sort());
});

test('a collection a server created in the gap is recognised even after the same facts were stored again', async () => {
  // A fact's id follows from its text, so most of the copy's ids can be back while one fact is not.
  const facts = [...FACTS, 'The spare key hangs by the door.', 'The printer is on the second floor.', 'Lunch is at noon.'];
  const inst = await install({ facts });
  breakFirstAlias(stopped);
  assert.equal((await reindex(inst)).code, 1);
  await serverCreatesCollection(inst, 'nomic-embed-text');
  for (const p of inst.before.filter((q) => facts.slice(1).includes(q.payload.data))) await putPoint(inst.name, p);

  const { code, out } = await reindex(inst);
  assert.equal(code, 1, 'a fresh run would leave the first fact behind');
  assert.ok(out.includes(await savedCopy(inst)), out);
});

test('a run that dies right after the alias moved is finished by --resume, also when the server stored more since', async () => {
  const inst = await install();
  breakFirstAlias(async (body) => {
    await qdrant.call('POST', '/collections/aliases', JSON.parse(body));
    return stopped();
  });
  assert.equal((await reindex(inst)).code, 1);
  assert.ok(await aliasTarget(inst.name), 'the alias did move');
  await putPoint(inst.name, storedLater('all-minilm'));

  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 0, out);
  assert.ok(out.includes(await savedCopy(inst)), `the report names the old collection: ${out}`);
  assert.match(out, /Verify: matches=true/, 'one entry more is no fault');
  assert.equal(entriesIn(await points(inst.name)).length, 5);
});

/** What another reindex does when it stops in the gap, after `write`, if given, was stored: returns its copy. */
async function anotherRunStops(inst, { write, recreate } = {}) {
  if (write) await putPoint(inst.name, write);
  const copy = `${inst.name}_before_reindex_20260102030405678`;
  await createCollection(copy, await sizeOf(inst.name));
  await qdrant.call('PUT', `/collections/${copy}/points?wait=true`, { points: await points(inst.name) });
  await qdrant.call('POST', '/collections/aliases', { actions: [{ create_alias: { alias_name: `${inst.name}_set_aside`, collection_name: copy } }] });
  await qdrant.call('DELETE', `/collections/${inst.name}`);
  if (recreate) await serverCreatesCollection(inst, recreate);
  return copy;
}
/** Does `act` once, right before the first request that `matches(method, path, body)`. */
const actOnce = (matches, act) => {
  let done = false;
  qdrant.intercept = async (...request) => {
    if (done || !matches(...request)) return undefined;
    done = true;
    await act();
    return undefined;
  };
};
const createsTarget = (method, url) => method === 'PUT' && /_[0-9a-f]{8}_\d{17}$/.test(url);

test('a run that reads the empty collection left by another run in the gap stops, and names the copy', async () => {
  const inst = await install();
  let copy;
  actOnce(createsTarget, async () => { copy = await anotherRunStops(inst, { recreate: 'nomic-embed-text' }); });
  const { code, out } = await reindex(inst);
  assert.equal(code, 1, 'it would finish without the facts');
  assert.ok(out.includes(copy), out);

  const resumed = await reindex(inst, { flags: ['--resume'] });
  assert.equal(resumed.code, 1, 'neither may --resume');
  assert.ok(resumed.out.includes(copy), resumed.out);
  assertSamePoints(await points(copy), inst.before);
});

test('a run does not take over a name that another run left empty with more entries in its copy', async () => {
  const inst = await install();
  let stamped = false;
  let copy;
  // Phase 5 looks up the name after phase 4 has stamped the rebuilt collection.
  actOnce((method, url, body) => {
    stamped ||= method === 'PUT' && url.endsWith('/points') && body.includes(STAMP_ID);
    return stamped && url === '/aliases';
  }, async () => {
    copy = await anotherRunStops(inst, { write: storedLater('nomic-embed-text') });
  });
  const { code, out } = await reindex(inst);
  assert.ok(copy, 'the other run was there');
  assert.equal(code, 1, 'the later fact would be left behind');
  assert.ok(out.includes(copy), out);
  assert.equal(await aliasTarget(inst.name), undefined);
});

for (const recreate of [undefined, 'nomic-embed-text']) {
  test(`without the checkpoint of a run that died in the gap${recreate ? ', after a server filled it' : ''}, the message says how to go on, and that works`, async () => {
    const inst = await install();
    breakFirstAlias(stopped);
    assert.equal((await reindex(inst)).code, 1);
    await rm(inst.checkpoint);
    if (recreate) await serverCreatesCollection(inst, recreate);
    const saved = await savedCopy(inst);

    const { code, out } = await reindex(inst);
    assert.equal(code, 1);
    assert.match(out, new RegExp(`${recreate ? `delete the collection ${inst.name} .*` : ''}create an alias ${inst.name} for ${saved}`));
    if (recreate) await qdrant.call('DELETE', `/collections/${inst.name}`);
    await qdrant.call('POST', '/collections/aliases', { actions: [{ create_alias: { alias_name: inst.name, collection_name: saved } }] });
    const again = await reindex(inst);
    assert.equal(again.code, 0, again.out);
    await assertMigrated(inst);
    assertSamePoints(await points(saved), inst.before);
  });
}

/** Stops a run right before it deletes the original. */
const stopBeforeDelete = (inst) => failOnce((method, url) => method === 'DELETE' && url === `/collections/${inst.name}`);

test('a resumed run does not take over a name that another run deleted, with a later fact only in that run\'s copy', async () => {
  const inst = await install();
  stopBeforeDelete(inst);
  assert.equal((await reindex(inst)).code, 1);
  await putPoint(inst.name, storedLater('nomic-embed-text'));
  breakFirstAlias(stopped);
  const other = { ...inst, checkpoint: `${inst.checkpoint}.other` };
  assert.equal((await reindex(other)).code, 1);
  const copies = (await collectionsOf(inst.name)).filter((n) => n.includes('_before_reindex_'));
  assert.equal(copies.length, 2);

  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 1, 'it was built without the later fact');
  assert.ok(out.includes(`create an alias ${inst.name} for ${copies[1]}`), out);

  assert.equal((await reindex(other, { flags: ['--resume'] })).code, 0);
  assert.ok((await points(inst.name)).some((p) => p.id === LATER));
});

test('the message names the copy of the run that stopped, not a fuller one left by a refused run', async () => {
  const inst = await install();
  stopBeforeDelete(inst);
  assert.equal((await reindex(inst)).code, 1);
  // A fact is forgotten, so the second run's copy holds less than the first one's.
  const gone = inst.before.find((p) => p.payload.data === FACTS[0]);
  await qdrant.call('POST', `/collections/${inst.name}/points/delete?wait=true`, { points: [gone.id] });
  breakFirstAlias(stopped);
  assert.equal((await reindex(inst)).code, 1);
  const copies = (await collectionsOf(inst.name)).filter((n) => n.includes('_before_reindex_'));

  const { code, out } = await reindex(inst);
  assert.equal(code, 1);
  assert.ok(out.includes(`create an alias ${inst.name} for ${copies[1]}`), out);
});

test('a copy that a stopped run left half-made is named when --resume refuses', async () => {
  const inst = await install();
  failOnce((method, url) => method === 'PUT' && /_before_reindex_\d+\/points$/.test(url));
  assert.equal((await reindex(inst)).code, 1);
  await putPoint(inst.name, storedLater('nomic-embed-text'));
  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 1);
  assert.match(out, /changed.*server/s);
  assert.ok(out.includes(await savedCopy(inst)), out);
});

test('an original without a stamp that a stopped run has marked: no message says to delete it, and the way out works', async () => {
  const inst = await install({ stamped: false });
  stopBeforeDelete(inst);
  assert.equal((await reindex(inst)).code, 1);
  await putPoint(inst.name, storedLater('nomic-embed-text'));
  for (const flags of [['--resume'], []]) {
    const { code, out } = await reindex(inst, { flags });
    assert.equal(code, 1);
    assert.doesNotMatch(out, /delete the collection/, 'it holds the only copy of the later fact');
    assert.match(out, new RegExp(`delete the alias ${inst.name}_set_aside`));
  }
  await qdrant.call('POST', '/collections/aliases', { actions: [{ delete_alias: { alias_name: `${inst.name}_set_aside` } }] });
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  assert.ok((await points(inst.name)).some((p) => p.id === LATER));
});

test('an alias of the same name as the mark that points somewhere else is not taken for one', async () => {
  const inst = await install();
  const mine = `${inst.name}_mybackup`;
  await createCollection(mine, 4);
  await qdrant.call('POST', '/collections/aliases', { actions: [{ create_alias: { alias_name: `${inst.name}_set_aside`, collection_name: mine } }] });
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  assert.ok((await collectionsOf(inst.name)).includes(mine));
});

test('a provider that repeats the key in its answer does not get it printed', async () => {
  const inst = await install();
  const echo = http.createServer((req, res) => {
    res.writeHead(401, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ error: { message: `Bad key: ${req.headers.authorization}` } }));
  });
  await new Promise((r) => echo.listen(0, '127.0.0.1', r));
  try {
    const { code, out } = await reindex(inst, {
      model: 'text-embedding-3-small',
      env: { UM_EMBEDDING_PROVIDER: 'openai', OPENAI_API_KEY: KEY, OPENAI_BASE_URL: `http://127.0.0.1:${echo.address().port}/v1` },
    });
    assert.equal(code, 1);
    assert.match(out, /FATAL: .*Bad key/);
    assert.equal(out.includes(KEY), false, out);
  } finally {
    echo.close();
  }
});

test('a damaged stamp on the collection in use does not carry the key into the checkpoint', async () => {
  const inst = await install();
  const stamp = inst.before.find((p) => p.payload.id === STAMP_ID);
  await putPoint(inst.name, { ...stamp, payload: { ...stamp.payload, stamp: DAMAGED_STAMP } });
  const { code, out } = await reindex(inst, { flags: ['--dry-run'] });
  assert.equal(code, 0, out);
  assert.equal((out + await readFile(inst.checkpoint, 'utf8')).includes(KEY), false);
});

test('when the delete went through but its answer was lost, the message names the copy and --resume finishes', async () => {
  const inst = await install();
  let lost = false;
  qdrant.intercept = async (method, url) => {
    if (lost || method !== 'DELETE' || url !== `/collections/${inst.name}`) return undefined;
    lost = true;
    await qdrant.call(method, url);
    return stopped();
  };
  const { code, out } = await reindex(inst);
  assert.equal(code, 1);
  assert.ok(out.includes(`the old ones are in ${await savedCopy(inst)},`), out);
  assert.equal((await reindex(inst, { flags: ['--resume'] })).code, 0);
  await assertMigrated(inst);
});

test('a rebuilt collection that lost its stamp is refused, and the way out in the message works', async () => {
  const inst = await install();
  failOnce((method, url, body) => url === '/collections/aliases' && body.includes('_set_aside'));
  assert.equal((await reindex(inst)).code, 1);
  const { target_collection: target } = JSON.parse(await readFile(inst.checkpoint, 'utf8'));
  const stamp = (await points(target)).find((p) => p.payload.id === STAMP_ID);
  await qdrant.call('POST', `/collections/${target}/points/delete?wait=true`, { points: [stamp.id] });
  const copy = await savedCopy(inst);

  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 1);
  assert.match(out, /has no stamp.*run again without --resume/i);
  const again = await reindex(inst);
  assert.equal(again.code, 0, again.out);
  // Both are full collections that nothing uses now.
  for (const name of [target, copy]) assert.match(again.out, new RegExp(`left alone: .*${name}`));
});

test('an entry that a server stores in the empty collection of the gap while --resume looks at the copy is kept', async () => {
  const inst = await install();
  breakFirstAlias(stopped);
  assert.equal((await reindex(inst)).code, 1);
  await serverCreatesCollection(inst, 'all-minilm');
  const copy = await savedCopy(inst);
  let looks = 0;
  // The last look at the copy before the empty collection would be removed.
  qdrant.intercept = async (method, url) => {
    if (url === `/collections/${copy}/points/scroll` && (looks += 1) === 2) await putPoint(inst.name, storedLater('all-minilm'));
    return undefined;
  };
  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(looks >= 2, true, 'the copy was looked at');
  assert.equal(code, 1, out);
  assert.ok((await points(inst.name)).some((p) => p.id === LATER));
});

test('a run that does not look for a server says to keep it stopped, and what happens otherwise', async () => {
  const inst = await install();
  failOnce((method, url) => method === 'PUT' && /_before_reindex_\d+$/.test(url));
  for (const flags of [['--no-server-probe'], ['--resume', '--no-server-probe']]) {
    const { out } = await reindex(inst, { flags });
    assert.match(out, /not looking for a running server.*stop the server.*until this run has finished.*can be lost/i);
  }
});

/** Something that answers at the port of the server, until the returned function is called. */
async function serverAnswers() {
  const server = http.createServer((req, res) => { res.statusCode = 401; res.end(); });
  await new Promise((r) => { server.listen(closedPort, '127.0.0.1', r); });
  return () => new Promise((r) => { server.closeAllConnections(); server.close(r); });
}

test('a running server stops the run before anything is made; without one it says where it looked', async () => {
  const inst = await install();
  const stop = await serverAnswers();
  try {
    const { code, out } = await reindex(inst);
    assert.equal(code, 1);
    assert.match(out, /server is responsive.*stop it before reindex/);
    assert.deepEqual(await collectionsOf(inst.name), [inst.name]);
  } finally {
    await stop();
  }
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  assert.match(out, new RegExp(`127\\.0\\.0\\.1:${closedPort} only.*stop the server.*wherever it runs.*can be lost`, 'i'));
});

test('--no-server-probe goes ahead beside whatever answers at that port', async () => {
  const inst = await install();
  const stop = await serverAnswers();
  try {
    const { code, out } = await reindex(inst, { flags: ['--no-server-probe'] });
    assert.equal(code, 0, out);
  } finally {
    await stop();
  }
});

test('a server that was started before --resume stops it, with the original in place', async () => {
  const inst = await install();
  failOnce((method, url, body) => method === 'PUT' && url.endsWith('/points') && body.includes(FACTS[1]));
  assert.equal((await reindex(inst)).code, 1);
  const { target_collection: target } = JSON.parse(await readFile(inst.checkpoint, 'utf8'));
  const found = await collectionsOf(inst.name);
  const rebuilt = await points(target);
  const stop = await serverAnswers();
  try {
    const { code, out } = await reindex(inst, { flags: ['--resume'] });
    assert.equal(code, 1);
    assert.match(out, /server is responsive/);
    assert.deepEqual(await collectionsOf(inst.name), found, 'nothing was made or deleted');
    assertSamePoints(await points(target), rebuilt, 'nor paid for');
  } finally {
    await stop();
  }
  assert.equal((await reindex(inst, { flags: ['--resume'] })).code, 0);
});

test('a server that is started while the entries are rebuilt stops the run before the original is touched', async () => {
  const inst = await install();
  let stop;
  actOnce((method, url, body) => method === 'PUT' && url.includes('/points') && body.includes(FACTS[1]), async () => { stop = await serverAnswers(); });
  try {
    const { code, out } = await reindex(inst);
    assert.ok(stop, 'it was started');
    assert.equal(code, 1);
    assert.match(out, /server is responsive/);
    assert.equal(await savedCopy(inst), undefined);
    assertSamePoints(await points(inst.name), inst.before);
  } finally {
    await stop?.();
  }
  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 0, out);
  await assertMigrated(inst);
});

test('a write that lands after the copy was checked still stops the run, with the original in place', async () => {
  const inst = await install();
  actOnce((method, url, body) => url === '/collections/aliases' && body.includes('_set_aside'), () => putPoint(inst.name, storedLater('nomic-embed-text')));
  const { code, out } = await reindex(inst);
  assert.equal(code, 1);
  assert.match(out, /changed.*server/s);
  assert.ok((await points(inst.name)).some((p) => p.id === LATER));
  // The mark is on the copy by now, and the original is still there: the next run is not misled.
  const again = await reindex(inst);
  assert.equal(again.code, 0, again.out);
  assert.ok((await points(inst.name)).some((p) => p.id === LATER));
});

test('--resume that must refuse does so before it copies anything', async () => {
  const inst = await install();
  failOnce((method, url) => method === 'PUT' && /_before_reindex_\d+$/.test(url));
  assert.equal((await reindex(inst)).code, 1);
  await putPoint(inst.name, storedLater('nomic-embed-text'));
  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 1);
  assert.match(out, /changed.*server/s);
  assert.equal(await savedCopy(inst), undefined, 'no copy is left behind for nothing');
});

test('a name that disappeared without any reindex is not taken over', async () => {
  const inst = await install();
  failOnce((method, url) => method === 'PUT' && /_before_reindex_\d+$/.test(url));
  assert.equal((await reindex(inst)).code, 1);
  await qdrant.call('DELETE', `/collections/${inst.name}`);
  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 1);
  assert.match(out, /no longer exists.*rebuilt entries are in/s);
  assert.equal(await aliasTarget(inst.name), undefined);
});

test('the collection in use is never cleaned up as a leftover, even with the damaged stamp of an earlier version', async () => {
  const inst = await install();
  assert.equal((await reindex(inst)).code, 0);
  const live = await aliasTarget(inst.name);
  const held = await points(live);
  const stamp = held.find((p) => p.payload.id === STAMP_ID);
  await putPoint(live, { ...stamp, payload: { ...stamp.payload, stamp: DAMAGED_STAMP } });
  const { code, out } = await reindex(inst, { model: 'mxbai-embed-large' });
  assert.equal(code, 0, out);
  assert.equal((await points(live)).length, held.length);
});

test('a write that lands during a later reindex stops it, with the alias where it was', async () => {
  const inst = await install();
  assert.equal((await reindex(inst)).code, 0);
  const first = await aliasTarget(inst.name);
  let written = false;
  qdrant.intercept = async (method, url) => {
    if (written || method !== 'PUT' || !url.endsWith('/points')) return undefined;
    written = true;
    await putPoint(inst.name, storedLater('all-minilm'));
    return undefined;
  };
  const { code, out } = await reindex(inst, { model: 'mxbai-embed-large' });
  assert.equal(written, true);
  assert.equal(code, 1);
  assert.match(out, /changed.*server/s);
  assert.equal(await aliasTarget(inst.name), first);
});

test('an incomplete copy of the old collection stops the run, with that collection in place', async () => {
  const inst = await install();
  let dropped = false;
  qdrant.intercept = async (method, url) => {
    if (dropped || method !== 'PUT' || !/_before_reindex_\d+\/points$/.test(url)) return undefined;
    dropped = true;
    return { status: 200, body: { result: { operation_id: 0, status: 'completed' }, status: 'ok', time: 0 } };
  };
  const { code, out } = await reindex(inst);
  assert.equal(dropped, true);
  assert.equal(code, 1);
  assert.match(out, /not a true copy.*--resume/s);
  assertSamePoints(await points(inst.name), inst.before);

  const resumed = await reindex(inst, { flags: ['--resume'] });
  assert.equal(resumed.code, 0, resumed.out);
  await assertMigrated(inst);
  assertSamePoints(await points(await savedCopy(inst)), inst.before);
});

test('--resume under another model is refused: one collection would hold the vectors of two', async () => {
  const inst = await install();
  failOnce((method, url, body) => method === 'PUT' && url.endsWith('/points') && body.includes(FACTS[1]));
  assert.equal((await reindex(inst)).code, 1);
  const { code, out } = await reindex(inst, { model: 'mxbai-embed-large', flags: ['--resume'] });
  assert.equal(code, 1);
  assert.match(out, /all-minilm.*mxbai-embed-large/s);
});

test('a collection that was in use is never deleted, even when its model comes round again', async () => {
  const inst = await install();
  assert.equal((await reindex(inst)).code, 0);
  const first = await aliasTarget(inst.name);
  await putPoint(inst.name, storedLater('all-minilm'));
  const held = await points(first);
  // Back to the old collection by hand, so the later fact is only in `first`.
  await qdrant.call('POST', '/collections/aliases', {
    actions: [{ delete_alias: { alias_name: inst.name } }, { create_alias: { alias_name: inst.name, collection_name: await savedCopy(inst) } }],
  });
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  assert.ok((await collectionsOf(inst.name)).includes(first), 'kept');
  assert.match(out, new RegExp(`left alone: .*${first}`), 'and named');
  assertSamePoints(await points(first), held);
});

test('a server that starts in that gap and creates an empty collection does not block the alias', async () => {
  const inst = await install();
  breakFirstAlias(async () => { await serverCreatesCollection(inst, 'all-minilm'); return undefined; });
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  await assertMigrated(inst);
  assertSamePoints(await points(await savedCopy(inst)), inst.before);
});

test('a rebuilt collection that is missing an entry is never swapped in', async () => {
  const inst = await install();
  let dropped = false;
  qdrant.intercept = async (method, url, body) => {
    if (dropped || method !== 'PUT' || !url.endsWith('/points') || !body.includes(FACTS[1])) return undefined;
    dropped = true;
    return { status: 200, body: { result: { operation_id: 0, status: 'completed' }, status: 'ok', time: 0 } };
  };
  const { code, out } = await reindex(inst);
  assert.equal(dropped, true);
  assert.equal(code, 1);
  assert.match(out, /holds 3 .*expected 4/);
  assert.equal(await aliasTarget(inst.name), undefined);
  assertSamePoints(await points(inst.name), inst.before, 'the live collection is untouched');
});

test('a run that fails partway through the rebuild continues with --resume, every entry once', async () => {
  const inst = await install();
  // The second doc: a repeated doc would show, since it gets a new id each time it is written.
  let docs = 0;
  failOnce((method, url, body) => method === 'PUT' && url.endsWith('/points') && body.includes('"type":"note"') && (docs += 1) === 2);
  const { code, out } = await reindex(inst);
  assert.equal(code, 1, out);
  assert.equal(JSON.parse(await readFile(inst.checkpoint, 'utf8')).processed_ids.length, 1, 'one doc was done');
  assertSamePoints(await points(inst.name), inst.before, 'the live collection is untouched');

  const resumed = await reindex(inst, { flags: ['--resume'] });
  assert.equal(resumed.code, 0, resumed.out);
  await assertMigrated(inst);
});

for (const written of [0, 2]) test(`a run that stopped with ${written} entries written and none recorded starts over with --resume`, async () => {
  const inst = await install();
  let puts = 0;
  failOnce((method, url) => method === 'PUT' && /_[0-9a-f]{8}_\d{17}\/points/.test(url) && (puts += 1) > written);
  assert.equal((await reindex(inst)).code, 1);
  const state = JSON.parse(await readFile(inst.checkpoint, 'utf8'));
  assert.equal((await points(state.target_collection)).length, written);
  // A killed process has not recorded them: the checkpoint is written every 100 entries.
  await writeFile(inst.checkpoint, JSON.stringify({ ...state, processed_ids: [] }));

  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 0, out);
  await assertMigrated(inst);
  assert.equal((await points(state.target_collection)).length, written, 'left as it was');
  assert.ok(out.includes(state.target_collection), 'and named');
});

// ---------- a provider that takes several texts in one request ----------

const MANY = Array.from({ length: 230 }, (_, i) => `Item ${i} is on shelf ${i * 7 + 1000}.`);
const onOpenAI = () => ({ model: OPENAI_MODEL, env: { UM_EMBEDDING_PROVIDER: 'openai', OPENAI_API_KEY: KEY, OPENAI_BASE_URL: openai.url } });
const toTarget = (method, url) => method === 'PUT' && /_[0-9a-f]{8}_\d{17}\/points/.test(url);
/** Qdrant normalises what it stores: the same direction is the same vector. */
const sameDirection = (a, b) => {
  const dot = (x, y) => x.reduce((n, v, i) => n + v * y[i], 0);
  return dot(a, b) / Math.sqrt(dot(a, a) * dot(b, b)) > 0.999999;
};

test('a hosted provider gets many entries in one request, Qdrant in one write, and every entry gets its own vector', async () => {
  const inst = await install({ facts: MANY });
  const writes = [];
  qdrant.intercept = async (method, url, body) => {
    if (toTarget(method, url)) writes.push(JSON.parse(body).points.length);
    return undefined;
  };
  openai.requests.length = 0;
  const { code, out } = await reindex(inst, onOpenAI());
  assert.equal(code, 0, out);
  await assertMigrated(inst, { provider: 'openai', model: OPENAI_MODEL, facts: MANY });
  assert.deepEqual(openai.requests.map((r) => r.length), [100, 100, 32, 1], '232 entries, then the stamp');
  assert.deepEqual(writes, [100, 100, 32, 1]);
  for (const p of entriesIn(await points(inst.name))) {
    assert.ok(sameDirection(p.vector, vectorFor(p.payload.data, SIZES[OPENAI_MODEL])), p.payload.data);
  }
});

test('a run that fails between two batches continues with --resume, and nothing is embedded twice', async () => {
  const inst = await install({ facts: MANY });
  let puts = 0;
  failOnce((method, url) => toTarget(method, url) && (puts += 1) === 2);
  const { code, out } = await reindex(inst, onOpenAI());
  assert.equal(code, 1, out);
  assert.equal(JSON.parse(await readFile(inst.checkpoint, 'utf8')).processed_ids.length, 100, 'the first batch is recorded, whole');
  assertSamePoints(await points(inst.name), inst.before, 'the live collection is untouched');

  openai.requests.length = 0;
  const resumed = await reindex(inst, { ...onOpenAI(), flags: ['--resume'] });
  assert.equal(resumed.code, 0, resumed.out);
  assert.deepEqual(openai.requests.map((r) => r.length), [100, 32, 1]);
  await assertMigrated(inst, { provider: 'openai', model: OPENAI_MODEL, facts: MANY });
});

// With the real SDK: the status of its error decides that the request is narrowed down.
test('a doc that the provider refuses is named with what the provider said, the entry before it is kept, and --resume finishes once the doc is changed', async (t) => {
  const inst = await install();
  openai.refuse = (texts) => texts.some((text) => text.includes('moon pulls'));
  t.after(() => { openai.refuse = null; });
  const { code, out } = await reindex(inst, onOpenAI());
  assert.equal(code, 1, out);
  assert.match(out, /refused a request that held only entry "authored\/ocean-tides\.md" \(status 400\): .*this input is too long/);
  const state = JSON.parse(await readFile(inst.checkpoint, 'utf8'));
  assert.deepEqual(state.processed_ids, ['authored/bread-oven.md'], 'what came before it is written and recorded');
  assert.deepEqual(entriesIn(await points(state.target_collection)).map((p) => p.payload.id), ['bread-oven']);
  assertSamePoints(await points(inst.name), inst.before, 'the live collection is untouched');

  const file = path.join(inst.vaultDir, 'authored', 'ocean-tides.md');
  await writeFile(file, (await readFile(file, 'utf8')).replace('The moon pulls the sea.', 'The sea follows the moon.'));
  const resumed = await reindex(inst, { ...onOpenAI(), flags: ['--resume'] });
  assert.equal(resumed.code, 0, resumed.out);
  await assertMigrated(inst, { provider: 'openai', model: OPENAI_MODEL });
});

test('Ctrl-C while the only batch is embedded stops the run before the swap, and --resume finishes it', { skip: process.platform === 'win32' && 'no SIGINT for a child process there' }, async (t) => {
  const inst = await install();
  let signalled = false;
  openai.before = (pid) => { openai.before = null; signalled = true; process.kill(pid, 'SIGINT'); };
  t.after(() => { openai.before = null; });
  const { code, out } = await reindex(inst, onOpenAI());
  assert.ok(signalled, `the run got as far as the provider\n${out}`);
  assert.equal(code, 0, out);
  assert.match(out, /cancelled by SIGINT after 4 entries/);
  assert.equal(await aliasTarget(inst.name), undefined);
  assertSamePoints(await points(inst.name), inst.before, 'the original is untouched');

  const resumed = await reindex(inst, { ...onOpenAI(), flags: ['--resume'] });
  assert.equal(resumed.code, 0, resumed.out);
  await assertMigrated(inst, { provider: 'openai', model: OPENAI_MODEL });
});

for (const [name, options] of [['one at a time', () => ({})], ['in batches', onOpenAI]]) {
  test(`docs that a killed run had written and not recorded are not doubled by --resume (${name})`, async () => {
    const inst = await install({ facts: MANY.slice(0, 120) });
    let puts = 0;
    failOnce((method, url) => toTarget(method, url) && (puts += 1) === (name === 'in batches' ? 2 : 110));
    assert.equal((await reindex(inst, options())).code, 1);
    const state = JSON.parse(await readFile(inst.checkpoint, 'utf8'));
    assert.ok((await points(state.target_collection)).length >= 100, 'both docs and more are written');
    // Killed, it would not have recorded the last of them.
    await writeFile(inst.checkpoint, JSON.stringify({ ...state, processed_ids: state.processed_ids.slice(0, 1) }));

    const { code, out } = await reindex(inst, { ...options(), flags: ['--resume'] });
    assert.equal(code, 0, out);
    const { model = 'all-minilm', env } = options();
    await assertMigrated(inst, { provider: env?.UM_EMBEDDING_PROVIDER, model, facts: MANY.slice(0, 120) });
  });
}

test('a fact with a number for an id is rebuilt like any other, 0 included', async () => {
  const inst = await install();
  for (const id of [0, 42]) await putPoint(inst.name, { ...storedLater('nomic-embed-text'), id });
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  assert.deepEqual((await points(inst.name)).map((p) => p.id).filter((id) => typeof id === 'number').sort((a, b) => a - b), [0, 42]);
});

test('a vault file that is gone when --resume needs it: the message says to start over, and that works', async () => {
  const inst = await install();
  failOnce((method, url, body) => method === 'PUT' && url.endsWith('/points') && body.includes('"type":"note"'));
  assert.equal((await reindex(inst)).code, 1);
  const state = JSON.parse(await readFile(inst.checkpoint, 'utf8'));
  await writeFile(inst.checkpoint, JSON.stringify({ ...state, processed_ids: state.snapshot.vault_paths.slice(0, 1) })); // one doc was done
  await rm(path.join(inst.vaultDir, state.snapshot.vault_paths[1]));
  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 1);
  assert.match(out, /is gone from the vault.*run again without --resume/i);
  const again = await reindex(inst);
  assert.equal(again.code, 0, again.out);
  assert.equal(entriesIn(await points(inst.name)).length, entriesIn(inst.before).length, 'the entry itself is kept');
});

// What versions up to 1.32.1 left behind: they got as far as phase 4, then stopped.
async function leaveOldPartialRun(inst) {
  await reindex(inst, { flags: ['--dry-run'] });
  const state = JSON.parse(await readFile(inst.checkpoint, 'utf8'));
  const target = `${inst.name}_4dc56b82`; // sha8 of ollama:all-minilm
  state.target_collection = target;
  await createCollection(target, 384);
  await qdrant.call('PUT', `/collections/${target}/points?wait=true`, {
    points: [
      { id: 1, vector: vectorFor('tides', 384), payload: { id: 'ocean-tides', userId: USER, data: 'tides' } },
      { id: 2, vector: vectorFor('bread', 384), payload: { id: 'bread-oven', userId: USER, data: 'bread' } },
      { id: 3, vector: vectorFor('stamp', 384), payload: { id: STAMP_ID, userId: '_um_system', data: 'embedding-stamp', stamp: { ...DAMAGED_STAMP, collection: target } } },
    ],
  });
  state.phase_completed = 4;
  state.snapshot = { vault_paths: ['authored/ocean-tides.md', 'authored/bread-oven.md'], fact_ids: [] };
  state.processed_ids = [...state.snapshot.vault_paths];
  await writeFile(inst.checkpoint, JSON.stringify(state));
  return target;
}

test('a new run replaces what an earlier partial run left: no doubled docs, no stored key', async () => {
  const inst = await install({ facts: [] });
  const target = await leaveOldPartialRun(inst);
  // Not a name that a reindex gives, so not its to remove, whatever is in it.
  const other = `${target}_kept`;
  await createCollection(other, 384);
  await putPoint(other, (await points(target)).find((p) => p.payload.id === STAMP_ID));
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  await assertMigrated(inst, { facts: [] });
  const left = await collectionsOf(inst.name);
  assert.equal(left.includes(target), false, 'removed, not left beside the new one');
  assert.ok(left.includes(other));
  for (const name of left.filter((n) => n !== other)) assert.doesNotMatch(JSON.stringify(await points(name)), /must-not-be-stored/);
});

test('a collection that only looks like a leftover is named and left alone: a date is eight hex digits too', async () => {
  const inst = await install();
  const mine = `${inst.name}_20261215`;
  await createCollection(mine, 4);
  await putPoint(mine, { id: 1, vector: [1, 0, 0, 0], payload: { userId: USER, data: 'the only copy' } });
  // And what a run leaves that dies while it fills its new collection.
  failOnce((method, url, body) => method === 'PUT' && url.endsWith('/points') && body.includes(FACTS[1]));
  assert.equal((await reindex(inst)).code, 1);
  const unfinished = (await collectionsOf(inst.name)).find((n) => /_[0-9a-f]{8}_\d{17}$/.test(n));

  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  for (const name of [mine, unfinished]) {
    assert.ok((await collectionsOf(inst.name)).includes(name), `${name} is still there`);
    assert.ok(out.includes(name), out);
  }
  assert.equal((await points(mine)).length, 1);
});

test('--resume refuses an earlier run whose stamp is damaged, and says how to clear it', async () => {
  const inst = await install({ facts: [] });
  await leaveOldPartialRun(inst);
  const { code, out } = await reindex(inst, { flags: ['--resume'] });
  assert.equal(code, 1);
  assert.match(out, /version that could not finish a reindex.*without --resume/);
  assert.equal(await aliasTarget(inst.name), undefined);
  assertSamePoints(await points(inst.name), inst.before, 'the live collection is untouched');
});

test('the wrong MEM0_USER_ID is refused before anything is built: the server would not see the result', async () => {
  const inst = await install();
  const { code, out } = await reindex(inst, { env: { MEM0_USER_ID: 'someone-else' } });
  assert.equal(code, 1);
  assert.match(out, /MEM0_USER_ID/);
  assert.deepEqual(await collectionsOf(inst.name), [inst.name]);
  assert.equal(existsSync(inst.checkpoint), false);
});

test('entries of another user id are not rebuilt, and the run says how many stay behind', async () => {
  const inst = await install();
  await putPoint(inst.name, { ...storedLater('nomic-embed-text'), payload: { ...storedLater('nomic-embed-text').payload, userId: 'someone-else' } });
  const { code, out } = await reindex(inst);
  assert.equal(code, 0, out);
  assert.match(out, /1 entries belong to another user id.*stay in the old collection/);
  assert.equal((await points(inst.name)).some((p) => p.id === LATER), false);
  assert.ok((await points(await savedCopy(inst))).some((p) => p.id === LATER));
});

test('a missing collection is refused, not created', async () => {
  const inst = await install();
  await qdrant.call('DELETE', `/collections/${inst.name}`);
  const { code, out } = await reindex(inst);
  assert.equal(code, 1);
  assert.match(out, /does not exist/);
  assert.deepEqual(await collectionsOf(inst.name), []);
});
