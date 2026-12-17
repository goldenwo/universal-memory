/**
 * server/test/init-memory-stamp-guard.test.mjs
 *
 * DE5 — startup guard wiring. The new `initMemoryWithGuard` function builds
 * Memory and then runs the embedding-stamp guard with three branches:
 *
 *   null      → writeStamp(currentEnv) + warn LEGACY_COLLECTION_STAMPED + verifyDim()
 *   match     → verifyDim()  (no write, no warn)
 *   mismatch  → fatal log per spec §6.2 + process.exit(1) — verifyDim NOT called
 *
 * The exported `initMemoryWithGuard({ memory, stamp, log, env, exit })` is a
 * DI seam used only for testing. Production callers use `initMemory()` which
 * builds the dependencies (memory, stamp, log, env=process.env) and delegates.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { initMemoryWithGuard, initMemory } from '../mem0-mcp-http.mjs';
import { compareStamp } from '../lib/embedding-stamp.mjs';

test('null stamp branch: writes stamp + emits LEGACY_COLLECTION_STAMPED warn + runs verifyDim', async () => {
  const stubMemory = {};
  const calls = [];
  const stamp = {
    read: async () => null,
    write: async (s) => calls.push(['write', s]),
    verifyDim: async () => calls.push(['verifyDim']),
    compare: () => 'match', // unused on null branch but mirrors createStampClient shape
  };
  const log = {
    warn: (obj, msg) => calls.push(['warn', obj.code, msg]),
    info: () => {},
    fatal: () => { throw new Error('should not fatal'); },
  };
  await initMemoryWithGuard({
    memory: stubMemory,
    stamp,
    log,
    env: { UM_EMBEDDING_PROVIDER: 'openai', UM_EMBEDDING_MODEL: 'text-embedding-3-small' },
  });
  assert.deepEqual(calls.map((c) => c[0]), ['write', 'warn', 'verifyDim']);
  assert.equal(calls.find((c) => c[0] === 'warn')[1], 'LEGACY_COLLECTION_STAMPED');
});

test('match branch: skips writeStamp, emits EMBEDDING_STAMP_MATCH info, runs verifyDim', async () => {
  const stubMemory = {};
  const calls = [];
  const currentStamp = { provider: 'openai', model: 'text-embedding-3-small', dim: 1536 };
  const stamp = {
    read: async () => currentStamp,
    write: async () => calls.push(['write']),
    verifyDim: async () => calls.push(['verifyDim']),
    compare: (a, e) => (a.provider === e.provider && a.model === e.model && a.dim === e.dim ? 'match' : 'mismatch'),
  };
  const log = {
    warn: () => calls.push(['warn']),
    info: (obj, msg) => calls.push(['info', obj.code, msg]),
    fatal: () => { throw new Error('no fatal'); },
  };
  await initMemoryWithGuard({
    memory: stubMemory,
    stamp,
    log,
    env: { UM_EMBEDDING_PROVIDER: 'openai', UM_EMBEDDING_MODEL: 'text-embedding-3-small' },
  });
  // I1 review fix: match branch must emit positive observability signal
  // (EMBEDDING_STAMP_MATCH info log) before verifyDim runs.
  assert.deepEqual(calls.map((c) => c[0]), ['info', 'verifyDim']);
  const info = calls.find((c) => c[0] === 'info');
  assert.equal(info[1], 'EMBEDDING_STAMP_MATCH');
});

test('mismatch branch: fatal log + does NOT run verifyDim + message contains spec §6.2 reindex pointer', async () => {
  const stubMemory = {};
  const calls = [];
  const stamp = {
    read: async () => ({ provider: 'openai', model: 'text-embedding-3-small', dim: 1536 }),
    verifyDim: async () => calls.push(['verifyDim']),
    compare: (a, e) => (a.provider === e.provider && a.model === e.model && a.dim === e.dim ? 'match' : 'mismatch'),
  };
  let exited = false;
  const exit = () => { exited = true; throw new Error('process.exit'); };
  const log = {
    fatal: (obj, msg) => calls.push(['fatal', msg, obj]),
    info: () => {},
    warn: () => {},
  };
  await assert.rejects(
    () => initMemoryWithGuard({
      memory: stubMemory,
      stamp,
      log,
      env: { UM_EMBEDDING_PROVIDER: 'google', UM_EMBEDDING_MODEL: 'text-embedding-004' },
      exit,
    }),
    /process\.exit/,
  );
  assert.equal(exited, true);
  const fatal = calls.find((c) => c[0] === 'fatal');
  assert.ok(fatal, 'fatal log must be emitted');
  // Spec §6.2 commits the message to point at the reindex command and to surface
  // both stamped and configured shapes. Asserting these locks the DE→E coupling
  // (spec §13.1: guard's error message points at the CLI) at the contract level.
  assert.match(fatal[1], /`node --env-file=server\/\.env cli\/reindex\.mjs --confirm --no-server-probe`/, 'message must point at the CLI');
  assert.doesNotMatch(fatal[1], /um-cli/, 'there is no command of that name');
  assert.match(fatal[1], /Stamped:/i,                'must show stamped config');
  assert.match(fatal[1], /Configured:/i,             'must show configured env');
  assert.ok(!calls.some((c) => c[0] === 'verifyDim'), 'verifyDim must NOT run on mismatch');
});

test('null stamp branch with provider=google + no UM_EMBEDDING_MODEL uses registry default', async () => {
  // I1 regression: previous code's ternary returned the (already-falsy)
  // env.UM_EMBEDDING_MODEL on the non-openai branch, so google/anthropic/ollama
  // operators got model=undefined into the stamp + a downstream false fatal.
  // Fix sources the per-provider default from the registry (single SoT).
  const calls = [];
  const stamp = {
    read: async () => null,
    write: async (s) => calls.push(['write', s]),
    verifyDim: async () => calls.push(['verifyDim']),
    compare: () => 'match', // unused on null branch but mirrors createStampClient shape
  };
  const log = {
    warn: () => {},
    info: () => {},
    fatal: () => { throw new Error('should not fatal'); },
  };
  await initMemoryWithGuard({
    memory: {},
    stamp,
    log,
    env: { UM_EMBEDDING_PROVIDER: 'google' }, // no UM_EMBEDDING_MODEL
  });
  const writtenStamp = calls.find((c) => c[0] === 'write')[1];
  assert.ok(writtenStamp.model, 'model must be derived from registry default');
  assert.notEqual(writtenStamp.model, undefined, 'model must not be undefined');
  // Lock the contract to google's current registry default. If google.mjs
  // changes embeddingModel, this test forces the change to be intentional.
  assert.equal(writtenStamp.model, 'gemini-embedding-2');
});

test('verifyDim failure on match branch propagates as fatal', async () => {
  const stubMemory = {};
  const calls = [];
  const currentStamp = { provider: 'openai', model: 'text-embedding-3-small', dim: 1536 };
  const stamp = {
    read: async () => currentStamp,
    verifyDim: async () => { throw new Error('observed dim 768, stamped 1536'); },
    compare: (a, e) => (a.provider === e.provider && a.model === e.model && a.dim === e.dim ? 'match' : 'mismatch'),
  };
  const log = {
    fatal: (obj, msg) => calls.push(['fatal', msg]),
    info: () => {},
    warn: () => {},
  };
  await assert.rejects(
    () => initMemoryWithGuard({
      memory: stubMemory,
      stamp,
      log,
      env: { UM_EMBEDDING_PROVIDER: 'openai', UM_EMBEDDING_MODEL: 'text-embedding-3-small' },
      exit: () => { throw new Error('process.exit'); },
    }),
    /dim/,
  );
});

test('I3: undefined registry dim → fatal PRICING_REGISTRY_DIM_MISSING + exit(1) BEFORE stamp.read', async () => {
  // R3 mitigation: if pricing registry has no dim entry for (provider, model),
  // priceFor(...).dim is undefined. Without the gate, {dim: undefined} would
  // pollute the stamp on null branch and silently match on subsequent restarts.
  // Guard MUST fail-fast before stamp.read() runs.
  const stubMemory = {};
  const calls = [];
  let stampReadCalled = false;
  const stamp = {
    read: async () => { stampReadCalled = true; return null; },
    write: async () => calls.push(['write']),
    verifyDim: async () => calls.push(['verifyDim']),
    compare: () => 'match',
  };
  let exited = false;
  const exit = () => { exited = true; throw new Error('process.exit'); };
  const log = {
    fatal: (obj, msg) => calls.push(['fatal', obj.code, msg]),
    info: () => {},
    warn: () => {},
  };
  await assert.rejects(
    () => initMemoryWithGuard({
      memory: stubMemory,
      stamp,
      log,
      // anthropic/claude-haiku is a chat-only entry in PRICING — no `dim`
      // field. This drives priceFor(...).dim === undefined.
      env: { UM_EMBEDDING_PROVIDER: 'anthropic', UM_EMBEDDING_MODEL: 'claude-haiku-4-5-20251001' },
      exit,
    }),
    /process\.exit/,
  );
  assert.equal(exited, true, 'must call exit(1)');
  assert.equal(stampReadCalled, false, 'stamp.read must NOT run when dim is missing');
  const fatal = calls.find((c) => c[0] === 'fatal');
  assert.ok(fatal, 'fatal log must be emitted');
  assert.equal(fatal[1], 'PRICING_REGISTRY_DIM_MISSING', 'fatal code must be PRICING_REGISTRY_DIM_MISSING');
  assert.match(fatal[2], /pricing registry has no dim/i, 'message must mention pricing registry');
  assert.ok(!calls.some((c) => c[0] === 'write'), 'stamp.write must NOT run');
  assert.ok(!calls.some((c) => c[0] === 'verifyDim'), 'verifyDim must NOT run');
});

// A stamp client + log that record what the guard did; `memory` as mem0 leaves it after init,
// with the size it created the collection at.
function guardProbe(stored = null) {
  const calls = [];
  return {
    calls,
    names: () => calls.map((c) => c[0]),
    memoryOfSize: (dimension) => ({ config: { vectorStore: { config: { dimension } } } }),
    deps: {
      stamp: {
        read: async () => { calls.push(['read']); return stored; },
        write: async (s) => calls.push(['write', s]),
        verifyDim: async ({ dim }) => calls.push(['verifyDim', dim]),
        compare: compareStamp,
      },
      log: { info: () => {}, warn: () => {}, fatal: (obj, msg) => calls.push(['fatal', obj.code, msg]) },
      exit: () => { throw new Error('process.exit'); },
    },
  };
}

test('self-hosted provider: the stamp takes the size mem0 measured, not a size from the pricing table', async () => {
  const p = guardProbe();
  await initMemoryWithGuard({
    ...p.deps, memory: p.memoryOfSize(384),
    env: { UM_EMBEDDING_PROVIDER: 'ollama', UM_EMBEDDING_MODEL: 'all-minilm' },
  });
  assert.deepEqual(p.calls, [
    ['read'],
    ['write', { provider: 'ollama', model: 'all-minilm', dim: 384 }],
    ['verifyDim', 384],
  ]);
});

test('self-hosted provider: a model that now has another size than the stamp records → mismatch, no boot', async () => {
  const p = guardProbe({ provider: 'ollama', model: 'my-embed', dim: 1024 });
  await assert.rejects(() => initMemoryWithGuard({
    ...p.deps, memory: p.memoryOfSize(384),
    env: { UM_EMBEDDING_PROVIDER: 'ollama', UM_EMBEDDING_MODEL: 'my-embed' },
  }), /process\.exit/);
  assert.deepEqual(p.names(), ['read', 'fatal']);
  assert.equal(p.calls[1][1], 'EMBEDDING_STAMP_MISMATCH');
});

for (const size of [undefined, 0, NaN, '768']) {
  test(`self-hosted provider: measured size ${JSON.stringify(size) ?? size} is no size → fatal before the stamp is read`, async () => {
    const p = guardProbe();
    await assert.rejects(() => initMemoryWithGuard({
      ...p.deps, memory: p.memoryOfSize(size),
      env: { UM_EMBEDDING_PROVIDER: 'ollama' },
    }), /process\.exit/);
    assert.deepEqual(p.names(), ['fatal']);
    assert.equal(p.calls[0][1], 'EMBEDDING_DIM_UNMEASURED');
    assert.match(p.calls[0][2], /ollama\/nomic-embed-text/);
  });
}

test('paid provider missing from the pricing table is refused even when mem0 has a size', async () => {
  const p = guardProbe();
  await assert.rejects(() => initMemoryWithGuard({
    ...p.deps, memory: p.memoryOfSize(1536),
    env: { UM_EMBEDDING_PROVIDER: 'openai', UM_EMBEDDING_MODEL: 'text-embedding-not-listed' },
  }), /process\.exit/);
  assert.deepEqual(p.names(), ['fatal']);
  assert.equal(p.calls[0][1], 'PRICING_REGISTRY_DIM_MISSING');
});

// Live smoke test — confirms the no-arg `initMemory()` wrapper still constructs and
// returns a Memory instance for production callers. Skipped without UM_LIVE_TESTS
// (requires Qdrant + provider keys).
test('initMemory() with default deps still constructs and returns Memory instance', { skip: !process.env.UM_LIVE_TESTS }, async () => {
  const mem = await initMemory();
  assert.ok(mem);
});
