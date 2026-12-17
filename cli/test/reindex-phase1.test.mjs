import test from 'node:test';
import assert from 'node:assert/strict';
import { runPhase1Validate, resolveTargetDim } from '../reindex.mjs';

const baseDeps = {
  env: { UM_EMBEDDING_PROVIDER: 'google', UM_EMBEDDING_MODEL: 'text-embedding-004' },
  pricing: { priceFor: () => ({ in: 0.00001, out: 0, type: 'embed' }) },
  fetch: async () => { throw new Error('ECONNREFUSED'); },
  prompt: async () => 'y',
};

test('mismatch detected → proceed=true', async () => {
  const stamp = { read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }) };
  const ck = { write: async () => {} };
  const r = await runPhase1Validate({ ...baseDeps, stamp, checkpoint: ck, noServerProbe: true, confirmInteractive: true });
  assert.equal(r.proceed, true);
});

test('match (no real mismatch) → refuses with no-op error', async () => {
  const stamp = { read: async () => ({ provider: 'google', model: 'text-embedding-004', dim: 768 }) };
  const ck = { write: async () => {} };
  await assert.rejects(
    () => runPhase1Validate({ ...baseDeps, stamp, checkpoint: ck, noServerProbe: true, confirmInteractive: true }),
    /no-op|stamp matches/i,
  );
});

test('server responsive → refuses with stop-server guidance', async () => {
  const stamp = { read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }) };
  const respondingFetch = async () => ({ ok: true, json: async () => ({}) });
  const ck = { write: async () => {} };
  await assert.rejects(
    () => runPhase1Validate({ ...baseDeps, stamp, fetch: respondingFetch, checkpoint: ck, confirmInteractive: true }),
    /server is responsive.*stop it before reindex/i,
  );
});

test('server unreachable + no --no-server-probe → refuses with explicit choices', async () => {
  const stamp = { read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }) };
  const ck = { write: async () => {} };
  await assert.rejects(
    () => runPhase1Validate({ ...baseDeps, stamp, checkpoint: ck, noServerProbe: false, confirmInteractive: true }),
    /no server answers at .*stop it.*--no-server-probe/i,
  );
});

test('server unreachable + --no-server-probe → continues', async () => {
  const stamp = { read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }) };
  const ck = { write: async () => {} };
  const r = await runPhase1Validate({ ...baseDeps, stamp, checkpoint: ck, noServerProbe: true, confirmInteractive: true });
  assert.equal(r.proceed, true);
});

test('estimate includes per-entry cost from pricing', async () => {
  const stamp = { read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }) };
  const ck = { write: async () => {} };
  const r = await runPhase1Validate({ ...baseDeps, stamp, checkpoint: ck, noServerProbe: true, confirmInteractive: true });
  assert.ok(r.estimate.cost_usd >= 0);
  assert.ok(typeof r.estimate.entries === 'number');
});

test('phase-1 success writes checkpoint with phase_completed=1 atomically', async () => {
  const stamp = { read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }) };
  const writes = [];
  const ck = { write: async (state) => writes.push({ phase: state.phase_completed, hasEstimate: !!state.estimate }) };
  await runPhase1Validate({ ...baseDeps, stamp, checkpoint: ck, noServerProbe: true, confirmInteractive: true });
  // The LAST write must have BOTH the estimate AND phase_completed=1 (atomic-advance contract).
  const last = writes[writes.length - 1];
  assert.equal(last.phase, 1);
  assert.equal(last.hasEstimate, true);
});

test('provider+model match but dim differs → proceed=true (dim truncation case)', async () => {
  // OpenAI text-embedding-3-small supports dim truncation (e.g., 512 instead of
  // native 1536). A user changing only the dim has a legitimate reindex need —
  // the no-op gate must NOT falsely block it.
  const stamp = { read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }) };
  // Pricing stub returns dim=512 to simulate "user wants truncated 512-dim".
  const pricingWithDim = { priceFor: () => ({ in: 0.00001, out: 0, type: 'embed', dim: 512 }) };
  const ck = { write: async () => {} };
  const r = await runPhase1Validate({
    ...baseDeps,
    pricing: pricingWithDim,
    stamp,
    checkpoint: ck,
    env: { UM_EMBEDDING_PROVIDER: 'openai', UM_EMBEDDING_MODEL: 'text-embedding-3-small' },
    noServerProbe: true,
    confirmInteractive: true,
  });
  assert.equal(r.proceed, true);
  assert.equal(r.toShape.dim, 512);
  assert.equal(r.fromStamp.dim, 1536);
});

test('resolveTargetDim: measures a self-hosted model through the embedder the rebuild uses', async () => {
  const env = { UM_EMBEDDING_PROVIDER: 'ollama', UM_EMBEDDING_MODEL: 'all-minilm' };
  const memory = { embedder: { embed: async () => new Array(384).fill(0.1) } };
  assert.equal(await resolveTargetDim({ env, memory }), 384);
});

test('resolveTargetDim: refuses before any work when the size cannot be known', async () => {
  const memory = { embedder: { embed: async () => assert.fail('a paid provider must not be measured') } };
  await assert.rejects(
    () => resolveTargetDim({ env: { UM_EMBEDDING_PROVIDER: 'openai', UM_EMBEDDING_MODEL: 'not-listed' }, memory }),
    /vector size of openai\/not-listed/,
  );
  await assert.rejects(
    () => resolveTargetDim({
      env: { UM_EMBEDDING_PROVIDER: 'ollama', UM_EMBEDDING_MODEL: 'all-minilm' },
      memory: { embedder: { embed: async () => [] } },
    }),
    /vector size of ollama\/all-minilm/,
  );
});

test('resolveTargetDim: a probe that fails names the model and keeps the cause', async () => {
  const down = new TypeError('fetch failed');
  await assert.rejects(
    () => resolveTargetDim({
      env: { UM_EMBEDDING_PROVIDER: 'ollama', UM_EMBEDDING_MODEL: 'all-minilm' },
      memory: { embedder: { embed: async () => { throw down; } } },
    }),
    (err) => /could not measure the vector size of ollama\/all-minilm: fetch failed/.test(err.message) && err.cause === down,
  );
});

test('toDim (the size runReindex resolved) is the shape the checkpoint records when pricing lists none', async () => {
  const writes = [];
  const r = await runPhase1Validate({
    ...baseDeps,
    toDim: 384,
    stamp: { read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }) },
    checkpoint: { write: async (state) => writes.push(structuredClone(state)) },
    env: { UM_EMBEDDING_PROVIDER: 'ollama', UM_EMBEDDING_MODEL: 'all-minilm' },
    noServerProbe: true,
    confirmInteractive: true,
  });
  assert.deepEqual(r.toShape, { provider: 'ollama', model: 'all-minilm', dim: 384 });
  assert.deepEqual(writes.at(-1).to, r.toShape);
});

test('interactive prompt answered "n" → cancellation error', async () => {
  // Locks the contract gap: when the operator runs without --confirm and
  // answers "n" at the proceed prompt, runPhase1Validate must throw a clean
  // cancellation error (not silently return proceed=false, not write a
  // checkpoint).
  const stamp = { read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }) };
  const writes = [];
  const ck = { write: async (state) => writes.push(state) };
  await assert.rejects(
    () => runPhase1Validate({
      ...baseDeps,
      stamp,
      checkpoint: ck,
      noServerProbe: true,
      confirmInteractive: false,  // run interactively
      prompt: async () => 'n',     // user says no
    }),
    /cancelled|aborted/i,
  );
  // Cancellation must NOT have written a checkpoint — phase 1 only writes on
  // a successful confirm.
  assert.equal(writes.length, 0);
});
