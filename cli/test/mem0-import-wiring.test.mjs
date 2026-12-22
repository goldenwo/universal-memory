/**
 * `node cli/mem0-import.mjs` run as an operator runs it: a child process with nothing injected,
 * talking real HTTP to stand-ins for Qdrant, Ollama and OpenAI.
 *
 * Why this file exists: a checkout has its packages in server/node_modules only, and Node looks for
 * a package from the folder of the file that imports it. The tool imported two packages by name
 * from cli/, and the other tests inject both clients, so nothing noticed they were never found.
 * These tests notice only where no node_modules sits above cli/, as in CI; on any machine,
 * server/test/lint/cli-no-package-imports.test.mjs refuses such an import.
 */

import test, { after, before } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { readFile, writeFile } from 'node:fs/promises';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { tempDir } from '../../server/test/helpers/tmpdir.mjs';
import { parseManifest, serializeManifest } from '../lib/mem0-import-manifest.mjs';
import { startOllama, startQdrant, vectorFor } from './helpers/backends.mjs';

const CLI = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'mem0-import.mjs');
const USER = 'op';
const MODEL = 'all-minilm';
const SIZE = 384;
const KEY = 'your-api-key';
const FACTS = [
  { mem0_id: 'm1', text: 'The operator never reads the .env file', category: 'personal', keep: true, reason: 'a hard rule' },
  { mem0_id: 'm2', text: 'Current memory is empty', category: 'junk', keep: false, reason: 'no content' },
];

let ollama;
let qdrant;
let openai;
const prefix = `um_import_${randomBytes(4).toString('hex')}`;
before(async () => {
  ollama = await startOllama({ [MODEL]: SIZE });
  qdrant = await startQdrant();
  openai = await startOpenAI();
});
after(async () => {
  for (const { name } of (await qdrant.call('GET', '/collections')).collections) {
    if (name.startsWith(prefix)) await qdrant.call('DELETE', `/collections/${name}`);
  }
  await ollama.close();
  await qdrant.close();
  await openai.close();
});

/**
 * Answers a chat completion with a verdict on every fact it names, and keeps what was asked. Set
 * `refuses` to a fact's id to answer the request that names it as OpenAI answers a wrong key.
 */
async function startOpenAI() {
  const requests = [];
  const fake = { requests, refuses: null };
  const server = http.createServer(async (req, res) => {
    let text = '';
    for await (const chunk of req) text += chunk;
    const ids = [...JSON.parse(text).messages.at(-1).content.matchAll(/^- id '([^']+)'/gm)].map((m) => m[1]);
    requests.push({ url: req.url, authorization: req.headers.authorization, ids });
    if (ids.includes(fake.refuses)) {
      res.writeHead(401, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { message: 'Incorrect API key provided.', type: 'invalid_request_error' } }));
      return;
    }
    const results = ids.map((id) => {
      const { category, reason } = FACTS.find((f) => f.mem0_id === id) ?? { category: 'dev', reason: 'a project fact' };
      return { mem0_id: id, category, reason };
    });
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({
      choices: [{ index: 0, finish_reason: 'stop', message: { role: 'assistant', content: JSON.stringify({ results }) } }],
      usage: { prompt_tokens: 2, completion_tokens: 1 },
    }));
  });
  await new Promise((r) => { server.listen(0, '127.0.0.1', r); });
  return Object.assign(fake, {
    url: `http://127.0.0.1:${server.address().port}/v1`,
    close: () => new Promise((r) => { server.closeAllConnections(); server.close(r); }),
  });
}

/** A collection as the server leaves it: created, and stamped with the model it is for. */
async function createCollection() {
  const name = `${prefix}_${randomBytes(2).toString('hex')}`;
  await qdrant.call('PUT', `/collections/${name}`, { vectors: { size: SIZE, distance: 'Cosine' }, sparse_vectors: { bm25: { modifier: 'idf' } } });
  const stamp = { id: '_um_embedding_stamp', userId: '_um_system', stamp: { provider: 'ollama', model: MODEL, dim: SIZE } };
  await qdrant.call('PUT', `/collections/${name}/points?wait=true`, { points: [{ id: 1, vector: vectorFor('stamp', SIZE), payload: stamp }] });
  return name;
}
const imported = async (collection) => (await qdrant.call('POST', `/collections/${collection}/points/scroll`, {
  limit: 10, with_payload: true, filter: { must: [{ key: 'userId', match: { value: USER } }] },
})).points;
const writeManifest = (workdir, rows) =>
  writeFile(path.join(workdir, 'manifest.jsonl'), serializeManifest(rows.map((r) => ({ decided_by: 'judge', ...r }))));
const readManifest = async (workdir) => parseManifest(await readFile(path.join(workdir, 'manifest.jsonl'), 'utf8')).rows;

/** Runs the tool from a folder that is not the repo; resolves to its exit code and output. */
async function mem0Import({ workdir, collection = `${prefix}_unused`, env = {} }, ...args) {
  const child = spawn(process.execPath, [CLI, ...args, '--workdir', workdir], {
    cwd: workdir,
    env: {
      ...process.env,
      OPENAI_API_KEY: KEY,
      OPENAI_BASE_URL: openai.url,
      UM_EMBEDDING_PROVIDER: 'ollama',
      UM_EMBEDDING_MODEL: MODEL,
      UM_FACTS_PROVIDER: 'ollama',
      OLLAMA_HOST: ollama.url,
      QDRANT_HOST: qdrant.host,
      QDRANT_PORT: String(qdrant.port),
      QDRANT_COLLECTION: collection,
      MEM0_USER_ID: USER,
      MEM0_HISTORY_DB_PATH: path.join(workdir, 'history.db'),
      ...env, // a name set to undefined is not passed on
    },
  });
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  child.stderr.on('data', (d) => { out += d; });
  const code = await new Promise((r) => { child.on('close', r); });
  return { code, out };
}

test('--dump, then --judge: the model is asked, and its verdict is what the manifest holds', async () => {
  const workdir = tempDir('um-import-judge-');
  const source = path.join(workdir, 'source.jsonl');
  await writeFile(source, FACTS.map(({ mem0_id, text }) => `${JSON.stringify({ id: mem0_id, memory: text })}\n`).join(''));
  const dumped = await mem0Import({ workdir }, '--dump', '--source', source);
  assert.equal(dumped.code, 0, dumped.out);

  openai.requests.length = 0;
  const judged = await mem0Import({ workdir }, '--judge', '--yes');
  assert.equal(judged.code, 0, judged.out);
  assert.deepEqual(await readManifest(workdir), FACTS.map((f) => ({ ...f, decided_by: 'judge' })));
  assert.deepEqual(openai.requests, [{ url: '/v1/chat/completions', authorization: `Bearer ${KEY}`, ids: ['m1', 'm2'] }]);
});

test('--judge with a failed call: says why, exits 1, keeps the verdicts it got and asks only for the rest next time', async () => {
  const workdir = tempDir('um-import-judge-');
  const ids = Array.from({ length: 26 }, (_, i) => `f${i + 1}`); // the tool asks for 25 at a time
  await writeFile(path.join(workdir, 'mem0-dump.jsonl'), ids.map((mem0_id) => `${JSON.stringify({ mem0_id, text: `fact ${mem0_id}` })}\n`).join(''));
  const categories = async () => (await readManifest(workdir)).map((r) => r.category);

  openai.refuses = 'f26';
  const failed = await mem0Import({ workdir }, '--judge', '--yes');
  openai.refuses = null;
  assert.match(failed.out, /1 fact.*401 Incorrect API key provided/);
  assert.match(failed.out, /1 of 26 facts/);
  assert.equal(failed.code, 1, 'a stage that left facts without a verdict is not a success');
  assert.deepEqual(await categories(), [...Array(25).fill('dev'), 'unjudged']);

  openai.requests.length = 0;
  const again = await mem0Import({ workdir }, '--judge', '--yes');
  assert.equal(again.code, 0, again.out);
  assert.deepEqual(openai.requests.map((r) => r.ids), [['f26']]);
  assert.deepEqual(await categories(), Array(26).fill('dev'));
});

test('--judge with no key: says so and asks nothing; the cost line, and a run with nothing left to ask, need no key', async () => {
  const workdir = tempDir('um-import-judge-');
  await writeFile(path.join(workdir, 'mem0-dump.jsonl'), FACTS.map(({ mem0_id, text }) => `${JSON.stringify({ mem0_id, text })}\n`).join(''));
  const noKey = { workdir, env: { OPENAI_API_KEY: undefined } };

  const cost = await mem0Import(noKey, '--judge');
  assert.equal(cost.code, 0, cost.out);
  assert.match(cost.out, /COST: ~2 /);

  openai.requests.length = 0;
  const run = await mem0Import(noKey, '--judge', '--yes');
  assert.equal(run.code, 1, run.out);
  assert.match(run.out, /no verdict for 2 fact\(s\): OPENAI_API_KEY is not set/);
  assert.deepEqual(openai.requests, []);

  await writeManifest(workdir, FACTS); // every fact decided, as after a hand edit
  const decided = await readFile(path.join(workdir, 'manifest.jsonl'), 'utf8');
  const nothingToAsk = await mem0Import(noKey, '--judge', '--yes');
  assert.equal(nothingToAsk.code, 0, nothingToAsk.out);
  assert.equal(await readFile(path.join(workdir, 'manifest.jsonl'), 'utf8'), decided);
});

test('--apply: the kept fact is stored once, and a second run has nothing to write', async () => {
  const install = { workdir: tempDir('um-import-apply-'), collection: await createCollection() };
  await writeManifest(install.workdir, FACTS);

  const first = await mem0Import(install, '--apply', '--yes');
  assert.equal(first.code, 0, first.out);
  assert.match(first.out, /written 1 \/ skipped-unchanged 0 \/ dropped 1 \/ failed 0; count 1/);
  assert.deepEqual((await imported(install.collection)).map((p) => [p.payload.mem0_id, p.payload.data]), [['m1', FACTS[0].text]]);

  const second = await mem0Import(install, '--apply', '--yes');
  assert.equal(second.code, 0, second.out);
  assert.match(second.out, /written 0 \/ skipped-unchanged 1 \/ dropped 1 \/ failed 0; count 1/);
});

test('--apply with an unjudged fact: refuses and leaves the earlier import alone, until the operator decides it', async () => {
  const install = { workdir: tempDir('um-import-apply-'), collection: await createCollection() };
  const [fact] = FACTS;
  await writeManifest(install.workdir, [fact]);
  assert.equal((await mem0Import(install, '--apply', '--yes')).code, 0);
  const before = await imported(install.collection);
  assert.equal(before.length, 1);

  // What a failed judge call leaves, next to a fact that is new.
  const unjudged = { ...fact, category: 'unjudged', keep: false, reason: 'judge_error' };
  const added = { ...fact, mem0_id: 'm3', text: 'The office is in Leeds' };
  await writeManifest(install.workdir, [added, unjudged]);
  const refused = await mem0Import(install, '--apply', '--yes');
  assert.deepEqual(await imported(install.collection), before, 'nothing deleted, nothing added');
  assert.equal(refused.code, 1, refused.out);
  assert.match(refused.out, /1 fact.*m1.*--judge --yes.*"keep":true.*"decided_by":"user"/s);

  await writeManifest(install.workdir, [added, { ...unjudged, keep: true }]);
  const kept = await mem0Import(install, '--apply', '--yes');
  assert.equal(kept.code, 0, kept.out);
  assert.deepEqual((await imported(install.collection)).map((p) => p.payload.mem0_id).sort(), ['m1', 'm3']);

  await writeManifest(install.workdir, [added, { ...unjudged, decided_by: 'user' }]);
  const dropped = await mem0Import(install, '--apply', '--yes');
  assert.equal(dropped.code, 0, dropped.out);
  assert.deepEqual((await imported(install.collection)).map((p) => p.payload.mem0_id), ['m3']);
});
