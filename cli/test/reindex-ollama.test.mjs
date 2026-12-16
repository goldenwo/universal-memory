/**
 * The real runReindex and createMemoryInstance with only the network faked. The phase tests
 * inject every dependency, so they cannot see how the orchestrator wires the vector size through.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { createMemoryInstance, runReindex } from '../reindex.mjs';
import { tempDir } from '../../server/test/helpers/tmpdir.mjs';
import { fakeOllama, fakeQdrant, useFakeNetwork } from '../../server/test/helpers/fake-ollama-qdrant.mjs';

const models = { 'all-minilm': 384, llama3: 4096 };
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

// google, because its client goes through fetch, so a probe call would show up here.
for (const [given, dim, size] of [['without a size keeps the one the provider states', undefined, 3072], ['with a size uses that one', 384, 384]]) {
  test(`createMemoryInstance ${given}, with no probe call`, async (t) => {
    const qdrant = fakeQdrant();
    const network = useFakeNetwork(t, {
      ollama: fakeOllama({ models }), qdrant,
      env: { UM_EMBEDDING_PROVIDER: 'google', UM_GOOGLE_API_KEY: 'AIza-test-1234567890abcdef' },
    });
    try {
      const memory = await createMemoryInstance({ env: process.env, collection: 'memories', dim });
      await memory.getAll({ filters: { user_id: '__warmup__' }, topK: 1 });
    } finally {
      network.restore();
    }
    assert.equal(qdrant.collections.get('memories').size, size);
    assert.deepEqual(embeds(network.requests), []);
  });
}
