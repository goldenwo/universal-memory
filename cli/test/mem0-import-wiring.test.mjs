/**
 * `node cli/mem0-import.mjs` run as an operator runs it: a child process with nothing injected,
 * talking real HTTP to stand-ins for Qdrant, Ollama and OpenAI.
 *
 * Why this file exists: a checkout has its packages in server/node_modules only, and Node looks for
 * a package from the folder of the file that imports it. The tool imported two packages by name
 * from cli/, and the other tests inject both clients, so nothing noticed they were never found.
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
const collection = `um_import_${randomBytes(4).toString('hex')}`;
before(async () => {
  ollama = await startOllama({ [MODEL]: SIZE });
  qdrant = await startQdrant();
  openai = await startOpenAI();
});
after(async () => {
  for (const { name } of (await qdrant.call('GET', '/collections')).collections) {
    if (name.startsWith(collection)) await qdrant.call('DELETE', `/collections/${name}`);
  }
  await ollama.close();
  await qdrant.close();
  await openai.close();
});

/** Answers every chat completion with the judge's verdict on FACTS, and keeps what was asked. */
async function startOpenAI() {
  const requests = [];
  const server = http.createServer(async (req, res) => {
    let text = '';
    for await (const chunk of req) text += chunk;
    requests.push({ url: req.url, authorization: req.headers.authorization, body: JSON.parse(text) });
    const results = FACTS.map(({ mem0_id, category, reason }) => ({ mem0_id, category, reason }));
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({
      choices: [{ index: 0, finish_reason: 'stop', message: { role: 'assistant', content: JSON.stringify({ results }) } }],
      usage: { prompt_tokens: 2, completion_tokens: 1 },
    }));
  });
  await new Promise((r) => { server.listen(0, '127.0.0.1', r); });
  return {
    requests,
    url: `http://127.0.0.1:${server.address().port}/v1`,
    close: () => new Promise((r) => { server.closeAllConnections(); server.close(r); }),
  };
}

/** Runs the tool from a folder that is not the repo; resolves to its exit code and output. */
async function mem0Import(workdir, ...args) {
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
  const dumped = await mem0Import(workdir, '--dump', '--source', source);
  assert.equal(dumped.code, 0, dumped.out);

  const judged = await mem0Import(workdir, '--judge', '--yes');
  assert.equal(judged.code, 0, judged.out);
  // The exit code proves little: a failed call leaves its facts as `unjudged` and the stage goes on.
  const { rows } = parseManifest(await readFile(path.join(workdir, 'manifest.jsonl'), 'utf8'));
  assert.deepEqual(rows, FACTS.map((f) => ({ ...f, decided_by: 'judge' })));
  assert.equal(openai.requests.length, 1);
  assert.equal(openai.requests[0].url, '/v1/chat/completions');
  assert.equal(openai.requests[0].authorization, `Bearer ${KEY}`);
});

test('--apply: the kept fact is stored once, and a second run has nothing to write', async () => {
  const workdir = tempDir('um-import-apply-');
  await writeFile(path.join(workdir, 'manifest.jsonl'), serializeManifest(FACTS.map((f) => ({ ...f, decided_by: 'judge' }))));
  // A collection as the server leaves it: created, and stamped with the model it is for.
  await qdrant.call('PUT', `/collections/${collection}`, { vectors: { size: SIZE, distance: 'Cosine' }, sparse_vectors: { bm25: { modifier: 'idf' } } });
  const stamp = { id: '_um_embedding_stamp', userId: '_um_system', stamp: { provider: 'ollama', model: MODEL, dim: SIZE } };
  await qdrant.call('PUT', `/collections/${collection}/points?wait=true`, { points: [{ id: 1, vector: vectorFor('stamp', SIZE), payload: stamp }] });

  const first = await mem0Import(workdir, '--apply', '--yes');
  assert.equal(first.code, 0, first.out);
  assert.match(first.out, /written 1 \/ skipped-unchanged 0 \/ dropped 1 \/ failed 0; count 1/);
  const { points } = await qdrant.call('POST', `/collections/${collection}/points/scroll`, {
    limit: 10, with_payload: true, filter: { must: [{ key: 'userId', match: { value: USER } }] },
  });
  assert.deepEqual(points.map((p) => [p.payload.mem0_id, p.payload.data]), [['m1', FACTS[0].text]]);

  const second = await mem0Import(workdir, '--apply', '--yes');
  assert.equal(second.code, 0, second.out);
  assert.match(second.out, /written 0 \/ skipped-unchanged 1 \/ dropped 1 \/ failed 0; count 1/);
});
