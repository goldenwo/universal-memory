import test from 'node:test';
import assert from 'node:assert/strict';
import { rm, mkdir, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { runPhase2Snapshot, runPhase3Rebuild, installSigintHandler } from '../reindex.mjs';
import { parseFrontmatter } from '../../server/lib/frontmatter.mjs';
import { indexRecord } from '../../server/lib/index-record.mjs';
import { ProviderError } from '../../server/lib/provider/errors.mjs';
import { umAdd } from '../../server/lib/add.mjs';
import { tempDir } from '../../server/test/helpers/tmpdir.mjs';
import { vectorFor } from './helpers/backends.mjs';

// T21: docPoint (once rebuildOne) calls umAdd instead of newMemory.add, so newMemory must
// carry config.vectorStore.config.collectionName. Inject _qdrantClient and
// _embedProviderOverride via runPhase3Rebuild to avoid real Qdrant/embed calls.
function makeMemory() {
  return {
    config: { vectorStore: { config: { collectionName: 'test', host: 'localhost', port: 6333 } } },
  };
}

// A vault doc as parseFrontmatter returns it, with the type/id/title every indexed doc carries
// (#362: phase 3 refuses anything else, as reindexDoc does). id = the filename stem.
const vaultDoc = (relPath, extra = {}) => ({
  frontmatter: { type: 'note', id: path.posix.basename(relPath, '.md'), title: `Doc ${relPath}`, ...extra },
  body: 't',
});

// Default no-op embed seam (infer:false paths only need embed, not facts).
function makeEmbed() {
  return {
    embed: async () => ({ vector: [0, 0, 0], usage: { tokensIn: 0, tokensOut: 0 } }),
    supports: { embeddings: true },
  };
}

test('Phase 3 rebuilds entries; writes checkpoint after each', async () => {
  const writes = [];
  const newMemory = makeMemory();
  const _qdrantClient = { upsert: async (_col, { points }) => { writes.push(points[0]); } };
  const fact = { data: 'text', surfaces: ['mcp'], dedupCount: 3, createdAt: '2026-01-02T00:00:00.000Z' };
  const state = { schema_version: 1, snapshot: { vault_paths: ['a.md', 'b.md'], fact_ids: ['f1'] }, processed_ids: [] };
  const checkpoint = { write: async () => {} };
  await runPhase3Rebuild({
    newMemory, state, checkpoint,
    vault: { read: async (p) => vaultDoc(p), readFact: async (id) => ({ id, payload: fact }) },
    _qdrantClient,
    _embedProviderOverride: makeEmbed(),
  });
  assert.deepEqual(writes.map((p) => p.payload.id ?? p.id).sort(), ['a', 'b', 'f1'], 'a vault doc is stored under its frontmatter id');
  assert.deepEqual(writes.find((p) => p.id === 'f1'), { id: 'f1', vector: [0, 0, 0], payload: fact }, 'a fact is the same point with a new vector');
  assert.equal(state.phase_completed, 3);
});

test('Phase 3 reports a fact with no text and does not count it as rebuilt', async () => {
  const lines = [];
  const state = { schema_version: 1, snapshot: { vault_paths: [], fact_ids: ['f1'] }, processed_ids: [] };
  await runPhase3Rebuild({
    newMemory: makeMemory(), state, checkpoint: { write: async () => {} },
    vault: { readFact: async (id) => ({ id, payload: { project: 'p' } }) },
    _qdrantClient: { upsert: async () => assert.fail('there is nothing to embed') },
    _embedProviderOverride: makeEmbed(),
    out: { write: (s) => lines.push(s) },
  });
  assert.equal(state.skipped, 1);
  assert.match(lines.join(''), /skipped f1: no_text/);
});

// Issue #37 audit follow-up: the conditional read at docPoint (once rebuildOne) (`frontmatter.userId
// ?? RESOLVED_USER_ID`) is forward-compat for callers that supply explicit camel
// `userId` in frontmatter. The canonical schema does not define userId, so
// production today always takes the fallback. This test keeps the conditional
// branch alive: if frontmatter carries an explicit userId, it MUST win over
// RESOLVED_USER_ID and reach the qdrant payload unchanged.
test('Phase 3: explicit frontmatter.userId overrides RESOLVED_USER_ID fallback', async () => {
  const captured = [];
  const newMemory = makeMemory();
  const _qdrantClient = { upsert: async (_col, { points }) => { captured.push(points[0].payload.userId); } };
  const state = { schema_version: 1, snapshot: { vault_paths: ['a.md'], fact_ids: [] }, processed_ids: [] };
  const checkpoint = { write: async () => {} };
  await runPhase3Rebuild({
    newMemory, state, checkpoint,
    vault: { read: async (p) => vaultDoc(p, { userId: 'fm-explicit-user' }) },
    _qdrantClient,
    _embedProviderOverride: makeEmbed(),
  });
  assert.deepEqual(captured, ['fm-explicit-user'], 'explicit camel userId from frontmatter must reach qdrant payload');
});

test('Phase 3 retries on PROVIDER_RATELIMIT (429-then-success)', async () => {
  let attempts = 0;
  const newMemory = makeMemory();
  // Throw PROVIDER_RATELIMIT on first embed call, succeed on second.
  const _embedProviderOverride = {
    embed: async () => {
      attempts++;
      if (attempts < 2) throw new ProviderError({ class: 'PROVIDER_RATELIMIT', provider: 'openai', status: 429, message: '429', retryable: true });
      // success on second attempt
      return { vector: [0, 0, 0], usage: { tokensIn: 0, tokensOut: 0 } };
    },
    supports: { embeddings: true },
  };
  const _qdrantClient = { upsert: async () => {} };
  const state = { schema_version: 1, snapshot: { vault_paths: ['a.md'], fact_ids: [] }, processed_ids: [] };
  const checkpoint = { write: async () => {} };
  await runPhase3Rebuild({
    newMemory, state, checkpoint,
    vault: { read: async (p) => vaultDoc(p) },
    maxRetries: 3,
    _qdrantClient,
    _embedProviderOverride,
  });
  assert.equal(attempts, 2, 'retried once after 429');
  assert.deepEqual(state.processed_ids, ['a.md']);
});

test('Phase 3 surfaces RATELIMIT after exhausting retries with resume hint', async () => {
  const newMemory = makeMemory();
  const _embedProviderOverride = {
    embed: async () => { throw new ProviderError({ class: 'PROVIDER_RATELIMIT', provider: 'openai', status: 429, message: '429 always', retryable: true }); },
    supports: { embeddings: true },
  };
  const _qdrantClient = { upsert: async () => {} };
  const state = { schema_version: 1, snapshot: { vault_paths: ['a.md'], fact_ids: [] }, processed_ids: [] };
  const checkpoint = { write: async () => {} };
  await assert.rejects(
    () => runPhase3Rebuild({
      newMemory, state, checkpoint,
      vault: { read: async (p) => vaultDoc(p) },
      maxRetries: 2,
      _qdrantClient,
      _embedProviderOverride,
    }),
    (err) => err.class === 'PROVIDER_RATELIMIT' && /--resume/.test(err.message),
  );
});

test('Phase 3 final-entry recordPhase + processed_id batched in one writeCheckpoint call', async () => {
  const writeCalls = [];
  const newMemory = makeMemory();
  const _qdrantClient = { upsert: async () => {} };
  const state = { schema_version: 1, snapshot: { vault_paths: ['a.md'], fact_ids: [] }, processed_ids: [] };
  const checkpoint = { write: async (s) => writeCalls.push({ phase: s.phase_completed, processed: [...s.processed_ids] }) };
  await runPhase3Rebuild({
    newMemory, state, checkpoint,
    vault: { read: async (p) => vaultDoc(p) },
    _qdrantClient,
    _embedProviderOverride: makeEmbed(),
  });
  // The LAST write must have BOTH the final processed_id AND phase_completed=3.
  const last = writeCalls[writeCalls.length - 1];
  assert.equal(last.phase, 3);
  assert.deepEqual(last.processed, ['a.md']);
});

// I2 (durability): non-RATELIMIT errors must propagate, but progress made
// BEFORE the failed entry must be persisted so a `--resume` after the operator
// addresses the upstream/network issue picks up from the last completed entry.
test('Phase 3 persists progress before propagating non-RATELIMIT errors', async () => {
  const writes = [];
  let attempts = 0;
  const newMemory = makeMemory();
  // First embed call succeeds; second throws PROVIDER_UPSTREAM.
  const _embedProviderOverride = {
    embed: async () => {
      attempts++;
      if (attempts === 1) return { vector: [0, 0, 0], usage: { tokensIn: 0, tokensOut: 0 } };
      // Second entry fails with a non-rate-limit (PROVIDER_UPSTREAM) error.
      throw new ProviderError({ class: 'PROVIDER_UPSTREAM', provider: 'openai', status: 502, message: '502 bad gateway', retryable: true });
    },
    supports: { embeddings: true },
  };
  const _qdrantClient = { upsert: async () => {} };
  const state = { schema_version: 1, snapshot: { vault_paths: ['a.md', 'b.md'], fact_ids: [] }, processed_ids: [] };
  const checkpoint = { write: async (s) => writes.push({ phase: s.phase_completed, processed: [...s.processed_ids] }) };
  await assert.rejects(
    () => runPhase3Rebuild({
      newMemory, state, checkpoint,
      vault: { read: async (p) => vaultDoc(p) },
      _qdrantClient,
      _embedProviderOverride,
    }),
    (err) => err instanceof ProviderError && err.class === 'PROVIDER_UPSTREAM',
  );
  // The LAST write must show 'a.md' processed (durability) but phase_completed != 3 (didn't finish).
  assert.ok(writes.length >= 1, 'a checkpoint write must have happened before the throw');
  const last = writes[writes.length - 1];
  assert.deepEqual(last.processed, ['a.md'], 'pre-error progress must be persisted');
  assert.notEqual(last.phase, 3, 'phase must not be marked complete on error');
});

// M4 (atomic-advance contract for phase 2): snapshot AND phase_completed=2
// MUST land in a single `checkpoint.write(state)` call. Any "write snapshot,
// then bump phase, then write again" pattern would open a crash window where
// resume sees inconsistent state.
test('Phase 2 snapshot + phase_completed=2 land in single atomic write', async () => {
  const writes = [];
  const state = { schema_version: 1, processed_ids: [] };
  const checkpoint = { write: async (s) => writes.push({ phase: s.phase_completed, snapshot: s.snapshot ? { ...s.snapshot } : undefined }) };
  // Empty temp dir → vault walk returns []. listFactIds stub returns two IDs.
  const tmp = tempDir('reindex-phase2-');
  try {
    await runPhase2Snapshot({
      vault: { dir: tmp },
      oldMemory: { listFactIds: async () => ['fact-1', 'fact-2'] },
      state,
      checkpoint,
    });
  } finally {
    await rm(tmp, { recursive: true, force: true });
  }
  // Single atomic write — both fields set in the SAME call.
  assert.equal(writes.length, 1, 'phase 2 must call checkpoint.write exactly once (atomic advance)');
  assert.equal(writes[0].phase, 2);
  assert.deepEqual(writes[0].snapshot, { vault_paths: [], fact_ids: ['fact-1', 'fact-2'] });
});

// SIGINT (graceful cancel) — Phase 3 must check abortSignal between entries,
// persist progress made so far, and return cancelled=true without bumping
// phase_completed. Resume then picks up from the last completed entry.
test('Phase 3 honours abortSignal between entries: persists progress, returns cancelled, leaves phase_completed unset', async () => {
  const writes = [];
  const controller = new AbortController();
  let processedCount = 0;
  const newMemory = makeMemory();
  // After the first embed call succeeds, abort. The next loop iteration must
  // detect the signal BEFORE invoking umAdd for b.md.
  const _embedProviderOverride = {
    embed: async () => {
      processedCount++;
      if (processedCount === 1) controller.abort();
      return { vector: [0, 0, 0], usage: { tokensIn: 0, tokensOut: 0 } };
    },
    supports: { embeddings: true },
  };
  const _qdrantClient = { upsert: async () => {} };
  const state = {
    schema_version: 1,
    snapshot: { vault_paths: ['a.md', 'b.md', 'c.md'], fact_ids: [] },
    processed_ids: [],
  };
  const checkpoint = { write: async (s) => writes.push({ phase: s.phase_completed, processed: [...s.processed_ids] }) };
  const result = await runPhase3Rebuild({
    newMemory,
    state,
    checkpoint,
    vault: { read: async (p) => vaultDoc(p) },
    abortSignal: controller.signal,
    _qdrantClient,
    _embedProviderOverride,
  });
  // Only a.md was processed (b.md/c.md aborted before umAdd invoked).
  assert.equal(processedCount, 1, 'embed called exactly once before abort caught');
  assert.equal(result.cancelled, true, 'result.cancelled must be true on abort');
  assert.equal(result.processed, 1, 'result.processed reflects the single completed entry');
  // phase_completed must NOT advance to 3 — the phase did not finish.
  assert.notEqual(state.phase_completed, 3);
  // Durability: a.md is in processed_ids and at least one checkpoint was written
  // so --resume picks up from b.md.
  assert.deepEqual(state.processed_ids, ['a.md']);
  assert.ok(writes.length >= 1, 'at least one checkpoint write before bailing on abort');
  const last = writes[writes.length - 1];
  assert.notEqual(last.phase, 3, 'last checkpoint must not mark phase 3 complete');
  assert.deepEqual(last.processed, ['a.md']);
});

// SIGINT (pre-loop) — abortSignal already aborted before the loop body runs
// must short-circuit cleanly (no umAdd calls, write checkpoint, return
// cancelled=true).
test('Phase 3 honours pre-aborted signal: zero entries processed, cancelled=true', async () => {
  const controller = new AbortController();
  controller.abort();
  let embedCalls = 0;
  const newMemory = makeMemory();
  const _embedProviderOverride = {
    embed: async () => { embedCalls++; return { vector: [0, 0, 0], usage: { tokensIn: 0, tokensOut: 0 } }; },
    supports: { embeddings: true },
  };
  const _qdrantClient = { upsert: async () => {} };
  const state = {
    schema_version: 1,
    snapshot: { vault_paths: ['a.md', 'b.md'], fact_ids: [] },
    processed_ids: [],
  };
  const checkpoint = { write: async () => {} };
  const result = await runPhase3Rebuild({
    newMemory,
    state,
    checkpoint,
    vault: { read: async (p) => vaultDoc(p) },
    abortSignal: controller.signal,
    _qdrantClient,
    _embedProviderOverride,
  });
  assert.equal(embedCalls, 0, 'no umAdd calls when pre-aborted');
  assert.equal(result.cancelled, true);
  assert.equal(result.processed, 0);
  assert.notEqual(state.phase_completed, 3);
});

// installSigintHandler — first SIGINT calls controller.abort and logs a
// graceful-cancellation message. Disposer removes the listener so test
// processes don't leak handlers across tests.
test('installSigintHandler: first SIGINT aborts controller, logs message, disposer removes listener', () => {
  const out = { buf: '', write(s) { this.buf += s; } };
  const controller = new AbortController();
  const dispose = installSigintHandler({ controller, out, exitOnSecond: false });
  try {
    process.emit('SIGINT');
    assert.equal(controller.signal.aborted, true, 'first SIGINT aborts the controller');
    assert.match(out.buf, /cancellation requested/i, 'graceful-cancel message logged to out');
    // Second emit must not re-abort or re-log (already aborted; idempotent).
    const bufAfterFirst = out.buf;
    process.emit('SIGINT');
    assert.equal(out.buf, bufAfterFirst, 'second SIGINT is idempotent when exitOnSecond=false');
  } finally {
    dispose();
  }
  // After dispose, emitting SIGINT must NOT re-trigger our handler. node's
  // default SIGINT behavior would terminate the process — install a no-op
  // listener for the duration of this assertion to swallow it.
  const bufAfterDispose = out.buf;
  const swallow = () => {};
  process.on('SIGINT', swallow);
  try {
    process.emit('SIGINT');
    assert.equal(out.buf, bufAfterDispose, 'disposer must remove the listener — no further writes to out');
  } finally {
    process.off('SIGINT', swallow);
  }
});

// ---------- #362: the CLI admits and rebuilds vault docs by the server's own rule ----------

// The issue's probe: a raw capture (no frontmatter), state.md, an untitled note and one real doc.
const PROBE = {
  'captures/p/raw/2026-10-09.md': '## 2026-10-09T00:00:00.000Z user\n\nhello\n\n',
  'state/p/state.md': '---\ntype: state\nid: state-p\ntitle: State of play\n---\n\n# State\n',
  'notes/untitled.md': '---\ntype: note\nid: untitled\n---\n\nno title\n',
  'sessions/p/s1.md': '---\ntype: session_summary\nid: s1\ntitle: Session one\n---\n\nWhat happened.\n',
};

async function writeProbeVault() {
  const dir = tempDir('reindex-362-');
  for (const [rel, text] of Object.entries(PROBE)) {
    await mkdir(path.dirname(path.join(dir, rel)), { recursive: true });
    await writeFile(path.join(dir, rel), text);
  }
  return dir;
}

test('#362 Phase 2 snapshots only what reindexDoc would index; a raw capture, state.md and an untitled note are skipped and counted', async () => {
  const dir = await writeProbeVault();
  const lines = [];
  const factArgs = [];
  const state = { schema_version: 1, processed_ids: [] };
  try {
    const r = await runPhase2Snapshot({
      vault: { dir },
      oldMemory: { listFactIds: async (arg) => { factArgs.push(arg); return []; } },
      state,
      checkpoint: { write: async () => {} },
      out: { write: (s) => lines.push(s) },
    });
    assert.deepEqual(state.snapshot, { vault_paths: ['sessions/p/s1.md'], fact_ids: [] });
    assert.deepEqual(factArgs, [{ vaultIds: ['s1'] }], 'the admitted docs\' frontmatter ids decide which points are vault-backed');
    assert.deepEqual(r.skipped, { missing_fields: 2, state: 1 });
    assert.match(lines.join(''), /phase 2: 1 vault doc\(s\) to rebuild; skipped 3 not indexed by the server \(missing_fields 2, state 1\)/);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('#362 Phase 3 rebuilds a vault doc exactly as reindexDoc writes it: the shared record\'s text and metadata', async () => {
  const payloads = [];
  const _qdrantClient = { upsert: async (_col, { points }) => { payloads.push(points[0].payload); } };
  const parsed = parseFrontmatter(PROBE['sessions/p/s1.md']);
  const state = { schema_version: 1, snapshot: { vault_paths: ['sessions/p/s1.md'], fact_ids: [] }, processed_ids: [] };
  await runPhase3Rebuild({
    newMemory: makeMemory(), state, checkpoint: { write: async () => {} },
    vault: { read: async () => parsed },
    _qdrantClient,
    _embedProviderOverride: makeEmbed(),
  });
  const rec = indexRecord(parsed);
  assert.equal(payloads.length, 1);
  assert.equal(payloads[0].data, rec.text, 'title + body, not the bare body');
  for (const [k, v] of Object.entries(rec.metadata)) assert.equal(payloads[0][k], v, `metadata.${k}`);
});

test('#362 Phase 3 skips a snapshot path the rule refuses (a pre-#362 checkpoint resumed), counts it and completes', async () => {
  const payloads = [];
  const lines = [];
  const _qdrantClient = { upsert: async (_col, { points }) => { payloads.push(points[0].payload.id); } };
  const state = {
    schema_version: 1,
    snapshot: { vault_paths: ['captures/p/raw/2026-10-09.md', 'sessions/p/s1.md'], fact_ids: [] },
    processed_ids: [],
  };
  const r = await runPhase3Rebuild({
    newMemory: makeMemory(), state, checkpoint: { write: async () => {} },
    vault: { read: async (p) => parseFrontmatter(PROBE[p]) },
    _qdrantClient,
    _embedProviderOverride: makeEmbed(),
    out: { write: (s) => lines.push(s) },
  });
  assert.deepEqual(payloads, ['s1'], 'only the real doc is written');
  assert.equal(r.skipped, 1);
  assert.deepEqual(state.processed_ids, ['captures/p/raw/2026-10-09.md', 'sessions/p/s1.md'], 'the skipped path is not retried on resume');
  assert.equal(state.phase_completed, 3);
  assert.match(lines.join(''), /skipped captures\/p\/raw\/2026-10-09\.md: missing_fields/);
});

// ---------- several entries in one request ----------

const rateLimited = () => new ProviderError({ class: 'PROVIDER_RATELIMIT', provider: 'p', status: 429, message: 'slow down', retryable: true });
const refused = () => new ProviderError({ class: 'PROVIDER_CONFIG', provider: 'p', status: 400, message: 'this text is too long', retryable: false });

/** A provider that takes several texts in a request. `before(texts, n)` can throw on the nth request. */
function batchProvider({ texts = 3, bytes = 10_000, before = () => {} } = {}) {
  const requests = [];
  const answer = async (list) => {
    requests.push(list);
    await before(list, requests.length);
    return list.map((t) => vectorFor(t, 32));
  };
  return {
    requests,
    supports: { embeddings: true },
    embedBatch: { texts, bytes },
    embed: async (text) => ({ vector: (await answer([text]))[0], usage: {} }),
    embedMany: async (list) => ({ vectors: await answer(list), usage: {} }),
  };
}

/** Qdrant as phase 3 sees it. `before(points, n)` can throw on the nth write. */
function store({ before = () => {} } = {}) {
  const points = new Map();
  const writes = [];
  return {
    points,
    writes,
    upsert: async (_collection, { points: list }) => {
      writes.push(list.map((p) => p.id));
      before(list, writes.length);
      for (const p of list) points.set(p.id, p);
    },
  };
}

const factPayload = (id) => ({ data: `what ${id} says`, surfaces: ['mcp'], dedupCount: 3, createdAt: '2026-01-02T00:00:00.000Z' });
const batchVault = { read: async (p) => vaultDoc(p), readFact: async (id) => ({ id, payload: factPayload(id) }) };
const freshState = (fact_ids, vault_paths = []) => ({ schema_version: 1, snapshot: { vault_paths, fact_ids }, processed_ids: [] });
const rebuild = (state, { provider, qdrant = store(), saved = [], ...rest }) => runPhase3Rebuild({
  newMemory: makeMemory(), state, vault: batchVault, out: { write: () => {} }, retryBaseMs: 0,
  checkpoint: { write: async (s) => { saved.push(structuredClone(s)); } },
  _qdrantClient: qdrant, _embedProviderOverride: provider, ...rest,
});

test('Phase 3 embeds several entries in one request and writes them in one upsert, each with the vector of its own text', async () => {
  const provider = batchProvider({ texts: 3 });
  const qdrant = store();
  const state = freshState(['f1', 'f2', 'f3'], ['a.md', 'b.md']);
  const result = await rebuild(state, { provider, qdrant });
  assert.deepEqual(provider.requests.map((r) => r.length), [3, 2]);
  assert.deepEqual(qdrant.writes.map((w) => w.length), [3, 2]);
  const stored = [...qdrant.points.values()];
  for (const p of stored) assert.deepEqual(p.vector, vectorFor(p.payload.data, 32), p.payload.data);
  assert.equal(new Set(stored.map((p) => JSON.stringify(p.vector))).size, 5, 'no two of these texts have the same vector, so a swapped pair is seen');
  for (const id of ['f1', 'f2', 'f3']) assert.deepEqual(qdrant.points.get(id).payload, factPayload(id), 'a fact keeps its id and payload');
  assert.deepEqual(stored.map((p) => p.payload.id).filter(Boolean), ['a', 'b']);
  assert.deepEqual(state.processed_ids, ['a.md', 'b.md', 'f1', 'f2', 'f3']);
  assert.deepEqual(result, { processed: 5, skipped: 0 });
});

test('Phase 3 writes a vault doc from a batch with the payload umAdd gives it', async () => {
  const qdrant = store();
  await rebuild(freshState([], ['a.md', 'b.md']), { provider: batchProvider(), qdrant });
  const direct = store();
  const { text, metadata } = indexRecord(vaultDoc('a.md'));
  await umAdd({
    memory: makeMemory(), text, metadata, userId: 'test-user', infer: false, _systemMigration: true,
    _qdrantClient: direct, _embedProviderOverride: makeEmbed(),
  });
  const bare = ({ payload: { createdAt, ...rest } }) => ({ ...rest, createdAt: typeof createdAt });
  assert.deepEqual(bare([...qdrant.points.values()][0]), bare([...direct.points.values()][0]));
});

test('Phase 3 keeps a request within the texts and the bytes the provider states; a longer text goes alone', async () => {
  const long = 'é'.repeat(60); // 120 bytes
  const vault = { readFact: async (id) => ({ id, payload: { data: id.startsWith('long') ? long : 'x'.repeat(40) } }) };
  const provider = batchProvider({ texts: 3, bytes: 100 });
  await rebuild(freshState(['s1', 's2', 's3', 'long1', 's4']), { provider, vault });
  assert.deepEqual(provider.requests.map((r) => r.map((t) => Buffer.byteLength(t))), [[40, 40], [40], [120], [40]]);
  const many = batchProvider({ texts: 3 });
  await rebuild(freshState(['1', '2', '3', '4', '5', '6', '7']), { provider: many });
  assert.deepEqual(many.requests.map((r) => r.length), [3, 3, 1]);
});

test('Phase 3 sends a batch again after a rate limit, in halves, and writes every entry once', async () => {
  const provider = batchProvider({ texts: 4, before: (_texts, n) => { if (n === 1) throw rateLimited(); } });
  const qdrant = store();
  const state = freshState(['f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8']);
  await rebuild(state, { provider, qdrant });
  assert.deepEqual(provider.requests.map((r) => r.length), [4, 2, 2, 4], 'the batch after it is whole again');
  assert.deepEqual(qdrant.writes.flat(), ['f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8']);
  assert.equal(state.phase_completed, 3);
});

// Waiting does not help a request that is larger than the account may send in a minute, and
// every --resume would build the same one again.
test('Phase 3 gets past an allowance that is smaller than one batch', async () => {
  const provider = batchProvider({ texts: 100, before: (texts) => { if (texts.length > 3) throw rateLimited(); } });
  const ids = Array.from({ length: 100 }, (_, i) => `f${i}`);
  const qdrant = store();
  const state = freshState(ids);
  await rebuild(state, { provider, qdrant });
  assert.equal(state.phase_completed, 3);
  assert.deepEqual(qdrant.writes.flat(), ids);
});

test('Phase 3 gives every batch its own retries', async () => {
  // Each batch is refused twice: four refusals in all, with only two retries allowed for one batch.
  const provider = batchProvider({ texts: 2, before: (_texts, n) => { if (n % 3 !== 0) throw rateLimited(); } });
  const state = freshState(['f1', 'f2', 'f3', 'f4']);
  await rebuild(state, { provider, maxRetries: 2 });
  assert.equal(state.phase_completed, 3);
});

// Several entries in a request use up a per-minute allowance far sooner than one at a time did.
test('Phase 3 waits out a rate limit counted per minute, and says that it waits', async () => {
  const waits = [];
  const lines = [];
  const provider = batchProvider({ before: () => { throw rateLimited(); } });
  await assert.rejects(
    () => rebuild(freshState(['f1', 'f2']), {
      provider, retryBaseMs: undefined, _sleep: async (ms) => { waits.push(ms); }, out: { write: (s) => lines.push(s) },
    }),
    (err) => err.class === 'PROVIDER_RATELIMIT' && /--resume/.test(err.message) && /slow down/.test(err.message),
  );
  assert.ok(waits.reduce((a, b) => a + b, 0) >= 60_000, `${waits} ms`);
  assert.match(lines[0], /rate limit.*waiting 1 s.*slow down/, 'with what the provider says: it can be an empty account');
});

test('Phase 3 does not print a key that the provider repeats in a rate limit', async (t) => {
  process.env.SOME_API_KEY = 'your-key-must-not-be-printed';
  t.after(() => { delete process.env.SOME_API_KEY; });
  const lines = [];
  const provider = batchProvider({ before: (_texts, n) => {
    if (n === 1) throw new ProviderError({ class: 'PROVIDER_RATELIMIT', provider: 'p', status: 429, message: `no credit for ${process.env.SOME_API_KEY}`, retryable: true });
  } });
  await rebuild(freshState(['f1']), { provider, out: { write: (s) => lines.push(s) } });
  assert.match(lines.join(''), /no credit for \[API key\]/);
});

test('Phase 3 stops on Ctrl-C while it waits for a rate limit', async () => {
  const controller = new AbortController();
  const provider = batchProvider({ texts: 2, before: (_texts, n) => {
    if (n < 2) return;
    setTimeout(() => controller.abort(), 20);
    throw rateLimited();
  } });
  const saved = [];
  const started = performance.now();
  const result = await rebuild(freshState(['f1', 'f2', 'f3', 'f4']), { provider, saved, retryBaseMs: 30_000, abortSignal: controller.signal });
  assert.ok(performance.now() - started < 10_000, 'the rest of the wait is cut short');
  assert.deepEqual(result, { processed: 2, cancelled: true });
  assert.deepEqual(saved.at(-1).processed_ids, ['f1', 'f2']);
  assert.notEqual(saved.at(-1).phase_completed, 3);
});

test('Phase 3 finishes the batch in hand on Ctrl-C, then stops', async () => {
  const controller = new AbortController();
  const provider = batchProvider({ before: () => controller.abort() });
  const qdrant = store();
  const saved = [];
  const result = await rebuild(freshState(['f1', 'f2', 'f3', 'f4']), { provider, qdrant, saved, abortSignal: controller.signal });
  assert.deepEqual(result, { processed: 3, cancelled: true });
  assert.deepEqual(qdrant.writes, [['f1', 'f2', 'f3']]);
  assert.deepEqual(saved.at(-1).processed_ids, ['f1', 'f2', 'f3']);
});

// One entry at a time, nothing was read after Ctrl-C. An entry that cannot be read any more
// must not turn the stop into an error.
test('Phase 3 reads no further entry after Ctrl-C', async () => {
  const controller = new AbortController();
  const read = [];
  const vault = { readFact: async (id) => {
    read.push(id);
    if (id === 'f4') throw new Error('f4 cannot be read');
    return { id, payload: factPayload(id) };
  } };
  const provider = batchProvider({ texts: 2, before: () => controller.abort() });
  const result = await rebuild(freshState(['f1', 'f2', 'f3', 'f4', 'f5']), { provider, vault, abortSignal: controller.signal });
  assert.deepEqual(result, { processed: 2, cancelled: true });
  assert.deepEqual(read, ['f1', 'f2', 'f3'], 'f3 was read to see that the first batch was full');
});

// The phases after this one delete the original collection. The operator was told that the run stops.
test('Phase 3 stops on Ctrl-C during the last batch too; --resume has nothing left to embed', async () => {
  const controller = new AbortController();
  const saved = [];
  const result = await rebuild(freshState(['f1', 'f2']), {
    provider: batchProvider({ before: () => controller.abort() }), saved, abortSignal: controller.signal,
  });
  assert.deepEqual(result, { processed: 2, cancelled: true });
  const state = saved.at(-1);
  assert.deepEqual(state.processed_ids, ['f1', 'f2']);
  assert.notEqual(state.phase_completed, 3);
  const provider = batchProvider();
  await rebuild(state, { provider });
  assert.equal(provider.requests.length, 0);
  assert.equal(state.phase_completed, 3);
});

test('Phase 3 stops on Ctrl-C while its last checkpoint is written too: all is recorded, and the swap waits for --resume', async () => {
  const controller = new AbortController();
  const state = freshState(['f1', 'f2']);
  const result = await rebuild(state, {
    provider: batchProvider(), abortSignal: controller.signal,
    checkpoint: { write: async (s) => { if (s.phase_completed === 3) controller.abort(); } },
  });
  assert.deepEqual(result, { processed: 2, skipped: 0, cancelled: true });
  assert.equal(state.phase_completed, 3);
});

// One text too long fails its whole request. One at a time, everything before it was written.
test('Phase 3 narrows a refused batch down to the entry the provider refuses: the ones before it are written and recorded', async () => {
  const ids = ['f1', 'f2', 'f3', 'f4', 'f5', 'f6', 'f7', 'f8'];
  const provider = batchProvider({ texts: 8, before: (texts) => { if (texts.includes(factPayload('f6').data)) throw refused(); } });
  const qdrant = store();
  const saved = [];
  await assert.rejects(() => rebuild(freshState(ids), { provider, qdrant, saved }), /this text is too long/);
  assert.deepEqual(saved.at(-1).processed_ids, ['f1', 'f2', 'f3', 'f4', 'f5']);
  assert.deepEqual(qdrant.writes.flat(), ['f1', 'f2', 'f3', 'f4', 'f5'], 'each once');
  assert.deepEqual(provider.requests.at(-1), [factPayload('f6').data], 'the last request held that entry alone');
});

// Every --resume stops at the same entry, so the operator has to learn which one it is.
test('Phase 3 names the entry that the provider refuses, and keeps what the provider said', async () => {
  const named = (id) => (err) => err.class === 'PROVIDER_CONFIG' && err.status === 400 && err.message.includes(`"${id}"`)
    && /this text is too long/.test(err.message) && err.cause?.message === 'this text is too long';
  const batch = batchProvider({ texts: 4, before: (texts) => { if (texts.includes(factPayload('f3').data)) throw refused(); } });
  await assert.rejects(() => rebuild(freshState(['f1', 'f2', 'f3', 'f4']), { provider: batch }), named('f3'));
  const oneAtATime = batchProvider({ texts: 1, before: (_texts, n) => { if (n === 2) throw refused(); } });
  await assert.rejects(() => rebuild(freshState([], ['a.md', 'notes/b.md']), { provider: oneAtATime }), named('notes/b.md'));
});

// A key or a model that the provider does not accept is refused for every entry alike.
test('Phase 3 does not narrow down a refusal that is not about what the request holds: no entry is blamed, no request repeated', async () => {
  for (const status of [401, 403, 404]) {
    const thrown = new ProviderError({ class: 'PROVIDER_CONFIG', provider: 'p', status, message: 'this key is not accepted', retryable: false });
    const provider = batchProvider({ texts: 4, before: () => { throw thrown; } });
    const saved = [];
    await assert.rejects(() => rebuild(freshState(['f1', 'f2', 'f3', 'f4']), { provider, saved }), (err) => err === thrown, String(status));
    assert.equal(provider.requests.length, 1, String(status));
    assert.deepEqual(saved.at(-1).processed_ids, []);
    const alone = batchProvider({ texts: 1, before: () => { throw thrown; } });
    await assert.rejects(() => rebuild(freshState(['f1', 'f2']), { provider: alone }), (err) => err === thrown, `${status}, one entry in a request`);
  }
});

test('Phase 3 names a fact whose text is not a string, and sends nothing of it to the provider', async () => {
  const vault = { readFact: async (id) => ({ id, payload: { data: id === 'f2' ? { not: 'a text' } : `what ${id} says` } }) };
  const provider = batchProvider({ texts: 1 });
  const saved = [];
  await assert.rejects(() => rebuild(freshState(['f1', 'f2', 'f3']), { provider, vault, saved }), (err) => err.message.includes('"f2"') && /not a string/.test(err.message));
  assert.ok(provider.requests.flat().every((text) => typeof text === 'string'));
  assert.ok(!saved.at(-1).processed_ids.includes('f2'));
});

test('Phase 3 does not record a batch that Qdrant did not take; --resume writes it', async () => {
  const qdrant = store({ before: (_points, n) => { if (n === 2) throw new Error('qdrant stopped'); } });
  const saved = [];
  await assert.rejects(() => rebuild(freshState(['f1', 'f2', 'f3', 'f4', 'f5']), { provider: batchProvider({ texts: 2 }), qdrant, saved }), /qdrant stopped/);
  const state = saved.at(-1);
  assert.deepEqual(state.processed_ids, ['f1', 'f2']);
  const provider = batchProvider({ texts: 2 });
  await rebuild(state, { provider, qdrant });
  assert.deepEqual(provider.requests.flat(), ['f3', 'f4', 'f5'].map((id) => factPayload(id).data), 'nothing is paid for twice');
  assert.equal(qdrant.points.size, 5);
  assert.equal(state.phase_completed, 3);
});

// The count check before the swap subtracts `skipped`: counted twice, it would refuse the result.
test('Phase 3 counts a skipped entry once, also when the batch it was in fails and is resumed', async () => {
  const vault = { readFact: async (id) => ({ id, payload: id === 'empty' ? { project: 'p' } : factPayload(id) }) };
  const qdrant = store({ before: (_points, n) => { if (n === 1) throw new Error('qdrant stopped'); } });
  const saved = [];
  await assert.rejects(() => rebuild(freshState(['empty', 'f1']), { provider: batchProvider(), qdrant, saved, vault }), /qdrant stopped/);
  const state = saved.at(-1);
  await rebuild(state, { provider: batchProvider(), qdrant, vault });
  assert.equal(state.skipped, 1);
  assert.deepEqual([...qdrant.points.keys()], ['f1']);
  assert.deepEqual([...state.processed_ids].sort(), ['empty', 'f1']);
});

// A killed process wrote its last batches but did not record them. A fact is the same point again;
// a doc gets its id from the path and the collection, so it is too.
test('Phase 3 does not write a doc twice when a killed run had written it and not recorded it', async () => {
  const qdrant = store();
  const docs = ['a.md', 'b.md', 'sub/a.md'];
  await rebuild(freshState(['f1'], docs), { provider: batchProvider(), qdrant });
  const first = [...qdrant.points.keys()];
  assert.equal(first.length, 4, 'two docs with the same frontmatter id in two files stay two points');
  await rebuild(freshState(['f1'], docs), { provider: batchProvider(), qdrant });
  assert.deepEqual([...qdrant.points.keys()], first);

  const elsewhere = store();
  const newMemory = makeMemory();
  newMemory.config.vectorStore.config.collectionName = 'another-run';
  await rebuild(freshState([], docs), { provider: batchProvider(), qdrant: elsewhere, newMemory });
  assert.ok([...elsewhere.points.keys()].every((id) => /^[0-9a-f-]{36}$/.test(id) && !first.includes(id)), 'another collection gives other ids');
});

// A killed run and its --resume must agree on this id, also when the code was updated in between.
test('the point id of a vault doc is fixed by its collection and its path', async () => {
  const qdrant = store();
  await rebuild(freshState([], ['sub/a.md']), { provider: batchProvider(), qdrant });
  assert.deepEqual([...qdrant.points.keys()], ['0c853170-3ea4-80ca-8b8b-5e0912f31d49'], 'from the sha256 of ["test","sub/a.md"]');
});

// A doc is one point here, and counts as one before the swap. More from umAdd would be left out unseen.
test('Phase 3 stops, and names the doc, when umAdd does not write exactly one point for it', async () => {
  const writing = (calls) => async ({ text, _qdrantClient }) => {
    for (const n of calls) await _qdrantClient.upsert('test', { points: Array.from({ length: n }, () => ({ id: 'x', vector: null, payload: { data: text } })) });
  };
  for (const [calls, total] of [[[], 0], [[2], 2], [[1, 1], 2]]) {
    const qdrant = store();
    await assert.rejects(
      () => rebuild(freshState([], ['a.md']), { provider: batchProvider(), qdrant, _umAdd: writing(calls) }),
      (err) => err.message.includes('a.md') && err.message.includes(`${total} points`),
      JSON.stringify(calls),
    );
    assert.equal(qdrant.points.size, 0, 'nothing of it is written');
  }
});

test('Phase 3 records progress about every `progressEvery` entries, whatever the batch size', async () => {
  const ids = Array.from({ length: 10 }, (_, i) => `f${i}`);
  const saved = [];
  await rebuild(freshState(ids), { provider: batchProvider({ texts: 3 }), saved, progressEvery: 5 });
  assert.deepEqual(saved.map((s) => [s.processed_ids.length, s.phase_completed]), [[6, undefined], [10, 3]]);
});
