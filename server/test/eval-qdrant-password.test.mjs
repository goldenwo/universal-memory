/** The evaluations against a Qdrant that has a password (QDRANT__SERVICE__API_KEY). */

import test from 'node:test';
import assert from 'node:assert/strict';
import { connectQdrant } from '../eval/lib/qdrant.mjs';
import { preflightScratchGuard } from '../eval/dedup-effectiveness-eval.mjs';
import { umAdd } from '../lib/add.mjs';
import { getEmbedderConfig } from '../lib/embed.mjs';
import { getFactsLlmConfig } from '../lib/facts.mjs';
import { Memory } from '../lib/mem0.mjs';
import { umGetAll } from '../lib/mem0-read.mjs';
import { fakeOllama, fakeQdrant, useFakeNetwork } from './helpers/fake-ollama-qdrant.mjs';

const PASSWORD = 'a-password-for-this-test';

function network(t, { needed, sent }) {
  const net = useFakeNetwork(t, {
    qdrant: fakeQdrant({ password: needed }),
    ollama: fakeOllama({ models: { 'nomic-embed-text': 768, llama3: 4096 } }),
    env: { QDRANT__SERVICE__API_KEY: sent },
  });
  t.after(net.restore);
  return net;
}

/** What every live evaluation does: a scratch collection, mem0 on it, a write and a read. */
async function seedAndRead() {
  const { client, vectorStore } = await connectQdrant();
  await client.createCollection('eval_password', { vectors: { size: 768, distance: 'Cosine' } });
  const memory = new Memory({
    embedder: getEmbedderConfig(process.env),
    llm: getFactsLlmConfig(process.env),
    vectorStore: vectorStore('eval_password'),
  });
  await umAdd({ memory, text: 'the kettle is blue', userId: 'u', infer: false });
  const read = JSON.stringify(await umGetAll(memory, { userId: 'u' }));
  await memory._initPromise; // mem0 sets up its collections in the background; nothing may be left for the next test
  return read;
}

test('an evaluation sends the password on every request, its own and those of mem0', async (t) => {
  const { passwords } = network(t, { needed: PASSWORD, sent: PASSWORD });
  assert.match(await seedAndRead(), /the kettle is blue/);
  assert.ok(passwords.length > 5, `only ${passwords.length} requests reached Qdrant`);
  assert.deepEqual([...new Set(passwords)], [PASSWORD]);
});

test('without a password in the environment it sends none', async (t) => {
  const { passwords } = network(t, {});
  assert.match(await seedAndRead(), /the kettle is blue/);
  assert.deepEqual([...new Set(passwords)], [null]);
});

test('an evaluation with a Qdrant of its own can name another port', async () => {
  const env = { QDRANT_HOST: 'q', QDRANT_PORT: '6333', QDRANT__SERVICE__API_KEY: PASSWORD };
  const { client, port, vectorStore } = await connectQdrant({ env, port: 6533, checkCompatibility: false });
  assert.equal(port, 6533);
  assert.deepEqual(vectorStore('c').config, { host: 'q', port: 6533, collectionName: 'c', client });
});

test('the dedup evaluation takes a missing collection for an empty store, and a refusal for neither', async (t) => {
  const open = network(t, {});
  assert.equal((await preflightScratchGuard()).count, 0);
  open.restore();
  network(t, { needed: PASSWORD, sent: 'another-password' });
  await assert.rejects(preflightScratchGuard(), /Unauthorized/);
});
