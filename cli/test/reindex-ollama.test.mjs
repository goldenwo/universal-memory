/**
 * The real runReindex and createMemoryInstance with only the network faked. The phase tests
 * inject every dependency, so they cannot see how the orchestrator wires the vector size through.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { createMemoryInstance, main, runReindex } from '../reindex.mjs';
import { tempDir } from '../../server/test/helpers/tmpdir.mjs';
import { answerOpenAI } from '../../server/test/helpers/fake-embedding-apis.mjs';
import { fakeOllama, fakeQdrant, useFakeNetwork } from '../../server/test/helpers/fake-ollama-qdrant.mjs';

const models = { 'all-minilm': 384, llama3: 4096 };
// Nothing listens here: the stubbed fetch answers for it, and a client that does not use fetch is
// refused on this machine instead of reaching the real API.
const CLOSED_PORT = 'http://127.0.0.1:1';
const embeds = (requests) => requests.filter((url) => /\/api\/embed|googleapis\.com/.test(url));

/** A vault with one document, and what runReindex needs to rebuild it under all-minilm. */
function workdir() {
  const dir = tempDir('um-reindex-ollama-');
  const vaultDir = path.join(dir, 'vault');
  mkdirSync(path.join(vaultDir, 'authored', 'p'), { recursive: true });
  writeFileSync(path.join(vaultDir, 'authored', 'p', 'seed-1.md'),
    '---\nschema_version: 1\ntype: note\nid: seed-1\ntitle: "Seed one"\nstatus: current\nvalid_from: 2026-01-01T00:00:00Z\n---\n\nThe quick brown fox.\n');
  const checkpointPath = path.join(dir, 'checkpoint.json');
  const quiet = { write: () => true };
  return {
    checkpointPath,
    checkpoint: () => JSON.parse(readFileSync(checkpointPath, 'utf8')),
    opts: { vaultDir, checkpointPath, confirm: true, noServerProbe: true, io: { stdout: quiet, stderr: quiet } },
  };
}

test('runReindex to an Ollama model: the rebuilt collection and the checkpoint take the measured size', async (t) => {
  // Creation is slower than the first embed, as with a warm model: phase 3 must still find the collection.
  const qdrant = fakeQdrant({ createMs: 50 });
  qdrant.collections.set('memories', { size: 768, points: new Map() });
  const w = workdir();
  const network = useFakeNetwork(t, { ollama: fakeOllama({ models }), qdrant, env: { UM_EMBEDDING_MODEL: 'all-minilm' } });
  try {
    // The alias swap (phase 5) needs more of Qdrant than the fake has; what counts is done by then.
    await runReindex({ ...w.opts, env: process.env }).catch(() => {});
  } finally {
    network.restore();
  }
  const state = w.checkpoint();
  assert.deepEqual(state.to, { provider: 'ollama', model: 'all-minilm', dim: 384 });
  assert.ok(state.phase_completed >= 3, `rebuild must finish, stopped after phase ${state.phase_completed}`);
  const rebuilt = qdrant.collections.get(state.target_collection);
  assert.equal(rebuilt.size, 384);
  assert.equal([...rebuilt.points.values()].filter((p) => p.payload.id === 'seed-1').length, 1);
});

// The command the server's refusal prints reads server/.env, where the installer names Ollama as the
// container reaches it. Outside a container that name is unknown, or misses an Ollama on 127.0.0.1.
test('the reindex command looks for an Ollama on this machine at localhost', async (t) => {
  const qdrant = fakeQdrant();
  qdrant.collections.set('memories', { size: 768, points: new Map() });
  const w = workdir();
  const network = useFakeNetwork(t, {
    qdrant,
    hosts: { 'http://localhost:11500': fakeOllama({ models }) },
    env: { UM_VAULT_DIR: w.opts.vaultDir, UM_EMBEDDING_MODEL: 'all-minilm', OLLAMA_HOST: 'http://host.docker.internal:11500' },
  });
  try {
    await main(['node', 'reindex.mjs', '--confirm', '--no-server-probe', '--checkpoint-path', w.checkpointPath]);
  } finally {
    network.restore();
  }
  assert.ok(embeds(network.requests).length > 0);
  assert.deepEqual(network.requests.filter((url) => url.includes('host.docker.internal')), []);
  assert.equal(w.checkpoint().to.dim, 384);
});

test('runReindex --resume on a checkpoint without a vector size refuses before it embeds anything', async (t) => {
  const qdrant = fakeQdrant();
  qdrant.collections.set('memories', { size: 384, points: new Map() });
  const w = workdir();
  writeFileSync(w.checkpointPath, JSON.stringify({
    schema_version: 1, phase_completed: 1, from: null, to: { provider: 'ollama', model: 'all-minilm' },
    target_collection: 'memories_0badc0de', processed_ids: [],
  }));
  const network = useFakeNetwork(t, { ollama: fakeOllama({ models }), qdrant, env: { UM_EMBEDDING_MODEL: 'all-minilm' } });
  try {
    await assert.rejects(runReindex({ ...w.opts, resume: true, env: process.env }), /no usable vector size.*without --resume/i);
  } finally {
    network.restore();
  }
  assert.deepEqual(embeds(network.requests), []);
  assert.equal(qdrant.collections.has('memories_0badc0de'), false);
});

// What the server's refusal after a switch to this model tells the operator to run.
test('runReindex from a 1536 collection to text-embedding-3-large: the rebuilt collection holds 3072', async (t) => {
  const qdrant = fakeQdrant();
  qdrant.collections.set('memories', { size: 1536, points: new Map() });
  const w = workdir();
  const network = useFakeNetwork(t, {
    qdrant,
    hosts: { [CLOSED_PORT]: answerOpenAI },
    env: {
      UM_EMBEDDING_PROVIDER: 'openai', UM_FACTS_PROVIDER: 'openai', UM_EMBEDDING_MODEL: 'text-embedding-3-large',
      UM_OPENAI_API_KEY: 'sk-test-placeholder', OPENAI_BASE_URL: `${CLOSED_PORT}/v1`,
    },
  });
  try {
    // It stops where it writes the stamp (phase 4), a fault of its own for every model. The size is
    // settled by then, and phase_completed below shows that nothing failed before.
    await runReindex({ ...w.opts, env: process.env }).catch(() => {});
  } finally {
    network.restore();
  }
  const state = w.checkpoint();
  assert.deepEqual(state.to, { provider: 'openai', model: 'text-embedding-3-large', dim: 3072 });
  assert.ok(state.phase_completed >= 3, `rebuild must finish, stopped after phase ${state.phase_completed}`);
  const rebuilt = qdrant.collections.get(state.target_collection);
  assert.equal(rebuilt.size, 3072);
  assert.equal([...rebuilt.points.values()].filter((p) => p.payload.id === 'seed-1').length, 1);
});

test('runReindex refuses when the collection it would fill has another size than the one to be recorded', async (t) => {
  // Both sizes come from the pricing table, so on a fresh run they agree. A checkpoint recorded for
  // another model is how they can still differ.
  const qdrant = fakeQdrant();
  qdrant.collections.set('memories', { size: 3072, points: new Map() });
  const w = workdir();
  writeFileSync(w.checkpointPath, JSON.stringify({
    schema_version: 1, phase_completed: 1, from: null, to: { provider: 'openai', model: 'text-embedding-3-small', dim: 1536 },
    target_collection: 'memories_0badc0de', processed_ids: [],
  }));
  const network = useFakeNetwork(t, {
    ollama: fakeOllama({ models }), qdrant,
    env: { UM_EMBEDDING_PROVIDER: 'google', UM_EMBEDDING_MODEL: 'gemini-embedding-2', UM_GOOGLE_API_KEY: 'AIza-test-1234567890abcdef' },
  });
  try {
    await assert.rejects(runReindex({ ...w.opts, resume: true, env: process.env }), /size 3072.*openai\/text-embedding-3-small.*1536/);
  } finally {
    network.restore();
  }
  assert.deepEqual(embeds(network.requests), []);
});

test('runReindex --resume after the model was changed to one of another size refuses before it embeds the vault', async (t) => {
  const qdrant = fakeQdrant();
  qdrant.collections.set('memories', { size: 768, points: new Map() });
  const w = workdir();
  writeFileSync(w.checkpointPath, JSON.stringify({
    schema_version: 1, phase_completed: 1, from: null, to: { provider: 'ollama', model: 'all-minilm', dim: 384 },
    target_collection: 'memories_0badc0de', processed_ids: [],
  }));
  const network = useFakeNetwork(t, {
    ollama: fakeOllama({ models: { ...models, 'nomic-embed-text': 768 } }), qdrant, env: { UM_EMBEDDING_MODEL: 'nomic-embed-text' },
  });
  try {
    await assert.rejects(runReindex({ ...w.opts, resume: true, env: process.env }), /size 768.*ollama\/all-minilm.*384/);
  } finally {
    network.restore();
  }
  assert.equal(w.checkpoint().phase_completed, 1);
});

test('createMemoryInstance keeps the size the provider states, with no probe call', async (t) => {
  const qdrant = fakeQdrant();
  // google, because its client goes through fetch, so a probe call would show up here.
  const network = useFakeNetwork(t, {
    ollama: fakeOllama({ models }), qdrant,
    env: { UM_EMBEDDING_PROVIDER: 'google', UM_GOOGLE_API_KEY: 'AIza-test-1234567890abcdef' },
  });
  try {
    const memory = await createMemoryInstance({ env: process.env, collection: 'memories' });
    await memory.getAll({ filters: { user_id: '__warmup__' }, topK: 1 });
  } finally {
    network.restore();
  }
  assert.equal(qdrant.collections.get('memories').size, 3072);
  assert.deepEqual(embeds(network.requests), []);
});
