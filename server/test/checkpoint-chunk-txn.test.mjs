// server/test/checkpoint-chunk-txn.test.mjs — Task 5: server/lib/checkpoint-chunk-txn.mjs
//
// Pins spec §4.5's per-chunk transaction, in particular I5 (cursor advance
// strictly after the summary's durable rename, strictly before reindex): a
// crash/failure between rename and cursor-advance must re-digest the chunk
// next run (duplicate, never loss); a crash/failure after cursor-advance
// must leave a durable-but-unindexed doc. All DI-mocked — no real LLM calls.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import fsSync from 'node:fs';
import path from 'node:path';
import { Writable } from 'node:stream';
import { createHash } from 'node:crypto';
import { tempDir } from './helpers/tmpdir.mjs';
import { runChunkTransaction } from '../lib/checkpoint-chunk-txn.mjs';
import { _setLogStreamForTest } from '../lib/logger.mjs';
import { ProviderError } from '../lib/provider/errors.mjs';
import { CAPTURE_EVENTS } from '../lib/capture-events.mjs';
import { parseState, REQUIRED_SECTIONS, UNMERGED_SUMMARY_HEADING, MARKER_STATE_MERGE_UNAVAILABLE } from '../lib/state-cap.mjs';
import { listPendingReindex } from '../lib/pending-reindex.mjs';
import { buildLayers } from '../lib/layers.mjs';

const PROJECT = 'chunk-txn-test-proj';

// ---- log capture (pattern from checkpoint.test.mjs) ------------------------
function _attachLogCapture() {
  const captured = [];
  _setLogStreamForTest(new Writable({
    write(chunk, enc, cb) {
      for (const line of chunk.toString().split('\n')) {
        if (!line.trim()) continue;
        try { captured.push(JSON.parse(line)); } catch { /* ignore non-JSON */ }
      }
      cb();
    },
  }));
  return captured;
}
function _detachLogCapture() {
  _setLogStreamForTest(null);
}

// ---- fixture helpers ---------------------------------------------------------

function makeVault() {
  return tempDir('um-chunk-txn-test-');
}

function cursorPath(vault, project = PROJECT) {
  return path.join(vault, 'state', project, 'checkpoint-cursor.json');
}

function summaryPathFor(vault, id, project = PROJECT) {
  return path.join(vault, 'sessions', project, `${id}.md`);
}

/** Mirrors checkpoint-chunk-txn.mjs's deterministicSummaryId — used by tests to predict paths. */
function computeId(project, chunk) {
  const hash = createHash('sha256')
    .update(`${project}|${chunk.startFile}|${chunk.startOffset}|${chunk.endFile}|${chunk.endOffset}`)
    .digest('hex')
    .slice(0, 8);
  return `session-${chunk.coversFrom.slice(0, 10)}-${hash}`;
}

function baseConfig(overrides = {}) {
  return {
    schema_version: 1,
    cost_cap_usd_per_day_per_project: 0.50,
    summary_model: 'gpt-4o-mini',
    // #185 gate OFF by default — these tests exercise transaction mechanics,
    // not admission semantics (mirrors checkpoint.test.mjs's BASE_CONFIG).
    min_transcript_bytes: 0,
    min_transcript_turns: 0,
    ...overrides,
  };
}

function baseChunkingCfg(overrides = {}) {
  return {
    chunkMaxBytes: 200_000,
    maxChunksPerRun: 3,
    summarizeTimeoutMs: 5_000,
    autosupersedeTimeoutMs: 5_000,
    stateMergeTimeoutMs: 5_000,
    ...overrides,
  };
}

/** A chunk-builder.mjs-shaped chunk. Default window: 2026-08-10.md[0:500), 2 turns. */
function makeChunk(overrides = {}) {
  return {
    text: '## 2026-08-10T00:00:00.000Z user\nhi\n\n## 2026-08-10T00:01:00.000Z assistant\nhello\n\n',
    turnCount: 2,
    startFile: '2026-08-10.md',
    startOffset: 0,
    endFile: '2026-08-10.md',
    endOffset: 500,
    boundary: 'turn',
    coversFrom: '2026-08-10T00:00:00.000Z',
    coversUntil: '2026-08-10T00:01:00.000Z',
    ...overrides,
  };
}

function makeSummarizeFn(overrides = {}) {
  return async () => ({
    summary: overrides.summary ?? 'Mock chunk summary.',
    costUsd: overrides.costUsd ?? 0.001,
    tokensIn: overrides.tokensIn ?? 100,
    tokensOut: overrides.tokensOut ?? 50,
  });
}

function makeUpdateStateFn(overrides = {}) {
  return async ({ oldStateMd, newSummary }) => ({
    schema_version: 1,
    ok: true,
    mergedMd: overrides.mergedMd ?? `${oldStateMd}\n\n${newSummary}`,
    costUsd: 0,
    tokensIn: 0,
    tokensOut: 0,
    llmFailure: false,
  });
}

function baseArgs(vault, overrides = {}) {
  return {
    vaultDir: vault,
    project: PROJECT,
    chunk: makeChunk(),
    prevCursor: null,
    config: baseConfig(),
    chunkingCfg: baseChunkingCfg(),
    lane: null,
    persona: null,
    surface: 'test',
    skipStateMerge: false,
    ...overrides,
  };
}

function baseDeps(overrides = {}) {
  return {
    summarizeFn: makeSummarizeFn(),
    updateStateFn: makeUpdateStateFn(),
    reindexFn: async () => {},
    ...overrides,
  };
}

// ===========================================================================
// Section A — happy path + deterministic id + full ordering (I5) pin.
// ===========================================================================

test('happy path: steps run in order (I5 pinned via disk-state spies), committed shape complete', async () => {
  const vault = makeVault();
  const chunk = makeChunk();
  const summaryId = computeId(PROJECT, chunk);
  const order = [];

  const summarizeFn = async () => {
    order.push('summarize');
    assert.equal(fsSync.existsSync(cursorPath(vault)), false, 'cursor must not exist before summarize');
    assert.equal(fsSync.existsSync(summaryPathFor(vault, summaryId)), false, 'final summary must not exist before summarize');
    return { summary: 'Chunk summary body.', costUsd: 0.002, tokensIn: 120, tokensOut: 60 };
  };

  const updateStateFn = async ({ oldStateMd, newSummary }) => {
    order.push('stateMerge');
    assert.ok(order.indexOf('summarize') < order.indexOf('stateMerge'), 'state merge must run after summarize');
    assert.equal(fsSync.existsSync(summaryPathFor(vault, summaryId) + '.tmp'), true, 'summary .tmp must exist during state merge (phase 1 already ran)');
    assert.equal(fsSync.existsSync(summaryPathFor(vault, summaryId)), false, 'final summary must NOT exist yet during state merge (I5: rename is after)');
    assert.equal(fsSync.existsSync(cursorPath(vault)), false, 'cursor must NOT exist yet during state merge (I5: cursor advance is after rename)');
    return { schema_version: 1, ok: true, mergedMd: `${oldStateMd}\n\n${newSummary}`, costUsd: 0, tokensIn: 0, tokensOut: 0, llmFailure: false };
  };

  const reindexFn = async (relPath) => {
    order.push('reindex');
    assert.equal(relPath, `sessions/${PROJECT}/${summaryId}.md`);
    assert.equal(fsSync.existsSync(summaryPathFor(vault, summaryId)), true, 'final summary must already exist before reindex (I5: rename is before)');
    assert.equal(fsSync.existsSync(cursorPath(vault)), true, 'cursor must already be advanced before reindex (I5: cursor is before reindex)');
  };

  const result = await runChunkTransaction(
    baseArgs(vault, { chunk }),
    baseDeps({ summarizeFn, updateStateFn, reindexFn }),
  );

  assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);
  assert.deepEqual(order, ['summarize', 'stateMerge', 'reindex']);
  assert.equal(result.committed.summaryId, summaryId);
  assert.equal(result.committed.summaryPath, `sessions/${PROJECT}/${summaryId}.md`);
  assert.equal(result.committed.costUsd, 0.002);
  assert.equal(result.committed.tokensIn, 120);
  assert.equal(result.committed.tokensOut, 60);
  assert.ok(result.committed.nextCursor);
  assert.equal(result.committed.nextCursor.file, chunk.endFile);
  assert.equal(result.committed.nextCursor.offset, chunk.endOffset);
  assert.equal(result.committed.nextCursor.boundary, chunk.boundary);
  assert.equal(result.committed.nextCursor.last_summary_id, summaryId);
  // Round-1 review MINOR 3: pinned old-envelope fields carried out of the module.
  assert.equal(result.committed.stateUpdated, true);
  assert.equal(result.committed.statePath, `state/${PROJECT}/state.md`);

  // Round-1 review MINOR 6: the written frontmatter carries the chunk's exact
  // covers_from/covers_until — the sole source of §4.2's recovery watermark.
  const diskContent = await fs.readFile(summaryPathFor(vault, summaryId), 'utf8');
  assert.match(diskContent, new RegExp(`^covers_from: ${chunk.coversFrom}$`, 'm'));
  assert.match(diskContent, new RegExp(`^covers_until: ${chunk.coversUntil}$`, 'm'));

  // Deterministic id: identical window (fresh vault) -> same id.
  const vault2 = makeVault();
  const result2 = await runChunkTransaction(baseArgs(vault2, { chunk }), baseDeps());
  assert.equal(result2.committed.summaryId, summaryId, 'same content window must yield the same id');

  // Different window (same project, different end offset) -> different id.
  const differentChunk = makeChunk({ endOffset: 999 });
  const result3 = await runChunkTransaction(baseArgs(vault2, { chunk: differentChunk }), baseDeps());
  assert.notEqual(result3.committed.summaryId, summaryId, 'a different window must yield a different id');

  await fs.rm(vault, { recursive: true, force: true });
  await fs.rm(vault2, { recursive: true, force: true });
});

// ===========================================================================
// Section B — ordering / crash-safety failure shapes.
// ===========================================================================

test('summarize failure: nothing written, cursor untouched, failed/summarize + capture.checkpoint failed emit', async () => {
  const vault = makeVault();
  const captured = [];

  const result = await runChunkTransaction(
    baseArgs(vault),
    baseDeps({
      summarizeFn: async () => { throw new Error('boom'); },
      recordCaptureEvent: (evt) => captured.push(evt),
    }),
  );

  assert.equal(result.committed, undefined);
  assert.equal(result.failed?.stage, 'summarize');
  assert.equal(result.failed.providerClass, 'upstream');
  assert.match(result.failed.message, /boom/);

  const sessionEntries = await fs.readdir(path.join(vault, 'sessions', PROJECT)).catch(() => []);
  assert.deepEqual(sessionEntries, [], 'no summary file (tmp or final) may exist');
  const cursorExists = await fs.stat(cursorPath(vault)).then(() => true, () => false);
  assert.equal(cursorExists, false, 'cursor must not be created');

  assert.equal(captured.length, 1);
  assert.equal(captured[0].event, CAPTURE_EVENTS.CHECKPOINT);
  assert.equal(captured[0].outcome, 'failed');

  await fs.rm(vault, { recursive: true, force: true });
});

test('summarize failure: ProviderError class maps to providerClass (ratelimit/config)', async () => {
  const vault = makeVault();

  const rl = await runChunkTransaction(baseArgs(vault), baseDeps({
    summarizeFn: async () => { throw new ProviderError({ class: 'PROVIDER_RATELIMIT', provider: 'test', status: 429, message: 'rate limited', retryable: true }); },
  }));
  assert.equal(rl.failed?.providerClass, 'ratelimit');

  const cfg = await runChunkTransaction(baseArgs(vault), baseDeps({
    summarizeFn: async () => { throw new ProviderError({ class: 'PROVIDER_CONFIG', provider: 'test', status: 400, message: 'bad key' }); },
  }));
  assert.equal(cfg.failed?.providerClass, 'config');

  const up = await runChunkTransaction(baseArgs(vault), baseDeps({
    summarizeFn: async () => { throw new ProviderError({ class: 'PROVIDER_UPSTREAM', provider: 'test', status: 503, message: 'down' }); },
  }));
  assert.equal(up.failed?.providerClass, 'upstream');

  await fs.rm(vault, { recursive: true, force: true });
});

test('summarize timeout: short ms + never-resolving fn -> failed/summarize (providerClass upstream), failed emit', async () => {
  const vault = makeVault();
  const captured = [];
  const result = await runChunkTransaction(
    baseArgs(vault, { chunkingCfg: baseChunkingCfg({ summarizeTimeoutMs: 20 }) }),
    baseDeps({
      summarizeFn: () => new Promise(() => {}), // never resolves
      recordCaptureEvent: (evt) => captured.push(evt),
    }),
  );
  assert.equal(result.failed?.stage, 'summarize');
  assert.equal(result.failed.providerClass, 'upstream');
  assert.match(result.failed.message, /timed out/i);
  assert.equal(captured[0]?.outcome, 'failed');
  await fs.rm(vault, { recursive: true, force: true });
});

test('phase-2 rename failure: .tmp orphan-marked, cursor unchanged, failed/phase2', async () => {
  const vault = makeVault();
  const chunk = makeChunk();
  const id = computeId(PROJECT, chunk);
  const finalPath = summaryPathFor(vault, id);
  // Pre-create a DIRECTORY at the deterministic final path: fs.rename(tmp, final)
  // then fails (portable across POSIX/Windows — no symlink privileges needed).
  await fs.mkdir(finalPath, { recursive: true });

  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, skipStateMerge: true }),
    baseDeps(),
  );

  assert.equal(result.failed?.stage, 'phase2', `expected phase2 failure, got: ${JSON.stringify(result)}`);
  assert.equal(result.committed, undefined);

  const tmpContent = await fs.readFile(finalPath + '.tmp', 'utf8');
  assert.match(tmpContent, /^status:\s*orphan_summary$/m, 'the .tmp must be marked orphan_summary');

  const cursorExists = await fs.stat(cursorPath(vault)).then(() => true, () => false);
  assert.equal(cursorExists, false, 'cursor must remain unwritten');

  await fs.rm(vault, { recursive: true, force: true });
});

// Round-1 review IMPORTANT 2: checkpoint.mjs:552-565 branches on
// phase2Err.code EBUSY/STATE_LOCK_CONTENTION to pick the 503-retryable
// envelope (pinned at checkpoint.test.mjs:672-685) + emit the lock-contention
// metric. Task 6 cannot restore either from `message` alone, so the raw error
// code must ride along on the failed/phase2 shape.
test('phase-2 failure: STATE_LOCK_CONTENTION error code rides along on the failed/phase2 shape', async () => {
  const vault = makeVault();
  const result = await runChunkTransaction(
    baseArgs(vault),
    baseDeps({
      updateStateFn: async () => {
        const err = new Error('state.md contention');
        err.code = 'STATE_LOCK_CONTENTION';
        throw err;
      },
    }),
  );
  assert.equal(result.failed?.stage, 'phase2', `expected phase2 failure, got: ${JSON.stringify(result)}`);
  assert.equal(result.failed.code, 'STATE_LOCK_CONTENTION');
  await fs.rm(vault, { recursive: true, force: true });
});

// Round-1 review IMPORTANT 1: fs.stat (which the original checkpoint.mjs-
// ported code used) FOLLOWS symlinks, so a symlink planted at the
// predictable .tmp path would have been read-then-rewritten THROUGH the
// link by markOrphanSummary — on Windows its own O_NOFOLLOW open is a no-op,
// so lstat-based detection is the only effective guard there. A symlink at
// the .tmp path must be left untouched, never marked.
test('phase-2 failure: a symlink planted at the .tmp path is left untouched, never marked through', { skip: process.platform === 'win32' }, async () => {
  const vault = makeVault();
  const chunk = makeChunk();
  const id = computeId(PROJECT, chunk);
  const finalPath = summaryPathFor(vault, id);
  await fs.mkdir(path.dirname(finalPath), { recursive: true });
  // A symlink at the .tmp path pointing at an outside file we must never see
  // mutated. This alone triggers the phase-2 symlink-refusal throw (before
  // any frontmatter is even built) and lands us in the catch under test.
  const outside = tempDir('um-chunk-txn-outside-');
  const outsideTarget = path.join(outside, 'outside.txt');
  await fs.writeFile(outsideTarget, 'pre-existing-outside-data', 'utf8');
  await fs.symlink(outsideTarget, finalPath + '.tmp', 'file');

  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, skipStateMerge: true }),
    baseDeps(),
  );
  assert.equal(result.failed?.stage, 'phase2', `expected phase2 failure, got: ${JSON.stringify(result)}`);

  const outsideContent = await fs.readFile(outsideTarget, 'utf8');
  assert.equal(outsideContent, 'pre-existing-outside-data', 'the symlink target must never be mutated');

  await fs.rm(vault, { recursive: true, force: true });
  await fs.rm(outside, { recursive: true, force: true });
});

test('cursor-write failure: doc durable, cursor unchanged, failed/cursor_write', async () => {
  const vault = makeVault();
  const chunk = makeChunk();
  const id = computeId(PROJECT, chunk);
  // Pre-create a DIRECTORY at the cursor's .tmp path so advanceCursor's
  // fs.open(O_CREAT|O_TRUNC) throws (EISDIR-class), portable cross-platform.
  await fs.mkdir(cursorPath(vault) + '.tmp', { recursive: true });

  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, skipStateMerge: true }),
    baseDeps(),
  );

  assert.equal(result.failed?.stage, 'cursor_write', `expected cursor_write failure, got: ${JSON.stringify(result)}`);
  assert.match(result.failed.message, /check free space on the vault volume/);

  const finalContent = await fs.readFile(summaryPathFor(vault, id), 'utf8');
  assert.ok(finalContent.includes('type: session_summary'), 'the summary doc must already be durable');

  const cursorExists = await fs.stat(cursorPath(vault)).then(() => true, () => false);
  assert.equal(cursorExists, false, 'the real cursor file (not the planted .tmp dir) must not exist');

  await fs.rm(vault, { recursive: true, force: true });
});

test('reindex exhaustion: cursor ADVANCED, doc durable, outcome=error, failed/reindex with summaryId+summaryPath', async () => {
  const vault = makeVault();
  const chunk = makeChunk();
  const id = computeId(PROJECT, chunk);
  const captured = [];

  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, skipStateMerge: true }),
    baseDeps({
      reindexFn: async () => { throw new Error('mem0 unavailable'); },
      retryDelaysMs: [0, 0, 0],
      retryJitterMaxMs: 0,
      recordCaptureEvent: (evt) => captured.push(evt),
    }),
  );

  assert.equal(result.failed?.stage, 'reindex');
  assert.equal(result.failed.summaryId, id);
  assert.equal(result.failed.summaryPath, `sessions/${PROJECT}/${id}.md`);
  assert.match(result.failed.message, /after 3 retries/);

  const cursor = JSON.parse(await fs.readFile(cursorPath(vault), 'utf8'));
  assert.equal(cursor.file, chunk.endFile);
  assert.equal(cursor.offset, chunk.endOffset);
  assert.equal(cursor.last_summary_id, id);

  const finalContent = await fs.readFile(summaryPathFor(vault, id), 'utf8');
  assert.ok(finalContent.length > 0, 'the doc must be durable despite reindex exhaustion');

  const errEvt = captured.find((e) => e.outcome === 'error');
  assert.ok(errEvt, 'capture.checkpoint outcome=error must be emitted');

  await fs.rm(vault, { recursive: true, force: true });
});

// Round-1 review MINOR 4: spec §4.5.6 — "per-chunk telemetry/counters still
// recorded" on reindex exhaustion. The doc is durable and the cursor already
// advanced, so that chunk's spend is real and must count against the daily
// cap even though this call reports failure (otherwise a later run under-
// counts the day's actual spend).
test('reindex exhaustion: per-chunk cost telemetry is still incremented (spec §4.5.6)', async () => {
  const vault = makeVault();
  const result = await runChunkTransaction(
    baseArgs(vault, { skipStateMerge: true }),
    baseDeps({
      summarizeFn: makeSummarizeFn({ costUsd: 0.02 }),
      reindexFn: async () => { throw new Error('mem0 unavailable'); },
      retryDelaysMs: [0, 0, 0],
      retryJitterMaxMs: 0,
    }),
  );
  assert.equal(result.failed?.stage, 'reindex', `expected reindex failure, got: ${JSON.stringify(result)}`);

  const today = new Date().toISOString().slice(0, 10);
  const costFile = path.join(vault, '.telemetry', `${today}-${PROJECT}.count`);
  const spent = parseFloat(await fs.readFile(costFile, 'utf8'));
  assert.ok(Math.abs(spent - 0.02) < 1e-9, `expected ~0.02, got ${spent}`);

  await fs.rm(vault, { recursive: true, force: true });
});

// ===========================================================================
// Section C — #185 thin gate (AND-composition), applied to the chunk.
// ===========================================================================

test('thin gate: below both floors -> {thin:true, transcriptBytes, transcriptTurns}, no summarize call, cursor untouched', async () => {
  const vault = makeVault();
  let summarizeCalls = 0;
  const chunk = makeChunk({ text: 'short', turnCount: 1 });

  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, config: baseConfig({ min_transcript_bytes: 500, min_transcript_turns: 2 }) }),
    baseDeps({ summarizeFn: async () => { summarizeCalls += 1; return { summary: 'x', costUsd: 0, tokensIn: 0, tokensOut: 0 }; } }),
  );

  // Round-1 review MINOR 3: the #185 measurement is computed exactly once,
  // here — carried out on the shape rather than left for a drifted Task-6
  // re-derivation (mirrors the pinned abstention envelope's
  // transcript_bytes/transcript_turns, checkpoint.test.mjs:1471-1557).
  assert.deepEqual(result, { thin: true, transcriptBytes: Buffer.byteLength('short', 'utf8'), transcriptTurns: 1 });
  assert.equal(summarizeCalls, 0, 'summarizer must never see a thin chunk');
  const cursorExists = await fs.stat(cursorPath(vault)).then(() => true, () => false);
  assert.equal(cursorExists, false);

  await fs.rm(vault, { recursive: true, force: true });
});

test('thin gate: turn floor alone clears (bytes low, turns high) -> proceeds (AND-composition)', async () => {
  const vault = makeVault();
  const chunk = makeChunk({ text: 'hi', turnCount: 2 }); // 2 bytes < 500; 2 turns >= 2
  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, config: baseConfig({ min_transcript_bytes: 500, min_transcript_turns: 2 }) }),
    baseDeps(),
  );
  assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);
  await fs.rm(vault, { recursive: true, force: true });
});

test('thin gate: byte floor alone clears (bytes high, turns low) -> proceeds (AND-composition)', async () => {
  const vault = makeVault();
  const chunk = makeChunk({ text: 'x'.repeat(600), turnCount: 0 }); // 600 bytes >= 500; 0 turns < 2
  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, config: baseConfig({ min_transcript_bytes: 500, min_transcript_turns: 2 }) }),
    baseDeps(),
  );
  assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);
  await fs.rm(vault, { recursive: true, force: true });
});

// ===========================================================================
// Section D — §4.8 state-merge degrade matrix.
// ===========================================================================

test('state-merge degrade: updateStateFn resolves ok:false -> verbatim-append + marker, chunk still committed', async () => {
  const vault = makeVault();
  const oldState = 'Existing state content.';
  await fs.mkdir(path.join(vault, 'state', PROJECT), { recursive: true });
  await fs.writeFile(path.join(vault, 'state', PROJECT, 'state.md'), oldState, 'utf8');

  const result = await runChunkTransaction(
    baseArgs(vault),
    baseDeps({
      summarizeFn: makeSummarizeFn({ summary: 'New chunk summary body.' }),
      updateStateFn: async () => ({ schema_version: 1, ok: false, error: 'prompt missing' }),
    }),
  );
  assert.ok(result.committed, `expected committed despite degrade, got: ${JSON.stringify(result)}`);

  const stateMd = await fs.readFile(path.join(vault, 'state', PROJECT, 'state.md'), 'utf8');
  assert.ok(stateMd.includes(oldState), 'old state content preserved');
  assert.ok(stateMd.includes('New chunk summary body.'), 'new summary appended verbatim');
  assert.ok(stateMd.includes('<!-- state-merge-unavailable -->'), 'degrade marker present');

  await fs.rm(vault, { recursive: true, force: true });
});

test('state-merge degrade: updateStateFn resolves non-string mergedMd -> degrade', async () => {
  const vault = makeVault();
  const result = await runChunkTransaction(
    baseArgs(vault),
    baseDeps({
      summarizeFn: makeSummarizeFn({ summary: 'Body for non-string case.' }),
      updateStateFn: async () => ({ schema_version: 1, ok: true, mergedMd: 12345 }),
    }),
  );
  assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);

  const stateMd = await fs.readFile(path.join(vault, 'state', PROJECT, 'state.md'), 'utf8');
  assert.ok(stateMd.includes('Body for non-string case.'));
  assert.ok(stateMd.includes('<!-- state-merge-unavailable -->'));

  await fs.rm(vault, { recursive: true, force: true });
});

test('state-merge degrade: updateStateFn hangs past stateMergeTimeoutMs -> degrade, no throw', async () => {
  const vault = makeVault();
  const result = await runChunkTransaction(
    baseArgs(vault, { chunkingCfg: baseChunkingCfg({ stateMergeTimeoutMs: 20 }) }),
    baseDeps({
      summarizeFn: makeSummarizeFn({ summary: 'Body for hang case.' }),
      updateStateFn: () => new Promise(() => {}), // never resolves
    }),
  );
  assert.ok(result.committed, `expected committed despite hang, got: ${JSON.stringify(result)}`);

  const stateMd = await fs.readFile(path.join(vault, 'state', PROJECT, 'state.md'), 'utf8');
  assert.ok(stateMd.includes('Body for hang case.'));
  assert.ok(stateMd.includes('<!-- state-merge-unavailable -->'));

  await fs.rm(vault, { recursive: true, force: true });
});

// #326: the degrade doc is shaped by state-cap.mjs (spec 4.2.3), never sliced.
const FROZEN = new Date('2026-08-18T00:00:00.000Z');
const STATE_FM = '---\nschema_version: 1\ntype: state\nid: state-x\nstatus: current\nvalid_from: 2026-08-01T00:00:00.000Z\nproject: x\n---\n';
function sixSections(over = {}) {
  const s = {
    'Current focus': 'Focus.', 'In flight': '- item [2026-08-18]', 'Recent decisions': '- 2026-08-18: d',
    'Next actions': '- n', 'Open questions': '(none)', 'Environment': '(none)', ...over,
  };
  return REQUIRED_SECTIONS.map(n => `## ${n}\n${s[n]}\n`).join('');
}
async function seedState(vault, md) {
  await fs.mkdir(path.join(vault, 'state', PROJECT), { recursive: true });
  await fs.writeFile(path.join(vault, 'state', PROJECT, 'state.md'), md, 'utf8');
}
const readState = vault => fs.readFile(path.join(vault, 'state', PROJECT, 'state.md'), 'utf8');

test('state-merge degrade (1): a no-heading degrade doc over 3000 is shaped — <= 3000, six required sections ahead of the unmerged heading, marker last', async () => {
  const vault = makeVault();
  const hugeSummary = 'x'.repeat(4000);
  const captured = _attachLogCapture();
  let result;
  try {
    result = await runChunkTransaction(
      baseArgs(vault),
      baseDeps({
        summarizeFn: makeSummarizeFn({ summary: hugeSummary }),
        updateStateFn: async () => ({ schema_version: 1, ok: false }),
      }),
    );
  } finally {
    _detachLogCapture();
  }
  assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);

  // #342: the degrade branch's own shaping log lines (the #326 A6 read counts degraded merges
  // from them; updateStateFn failed, so update-state.mjs logged nothing here).
  const mine = msg => captured.filter(l => l.msg === msg && l.component === 'checkpoint-chunk-txn');
  const shaped = mine('state.shaped');
  assert.equal(shaped.length, 1, 'one state.shaped line from the txn');
  assert.equal(shaped[0].project, PROJECT);
  assert.ok(shaped[0].added.length > 0, 'the no-heading doc gained its required sections');
  const trimmed = mine('state.cap_trimmed');
  assert.equal(trimmed.length, 1, 'one state.cap_trimmed line from the txn');
  assert.equal(trimmed[0].project, PROJECT);
  assert.ok(trimmed[0].chars_before > 3000 && trimmed[0].chars_after <= 3000);

  const stateMd = await readState(vault);
  assert.ok(stateMd.length <= 3000, `expected <= 3000 chars, got ${stateMd.length}`);
  const p = parseState(stateMd);
  assert.deepEqual(p.sections.filter(s => s.required).map(s => s.name).sort(), [...REQUIRED_SECTIONS].sort());
  const unmergedIdx = p.sections.findIndex(s => s.unmerged);
  assert.ok(unmergedIdx >= 0 && p.sections.slice(0, unmergedIdx).filter(s => s.required).length === 6, 'six required sections ahead of the unmerged heading');
  assert.ok(stateMd.includes(`${UNMERGED_SUMMARY_HEADING}\n`));
  assert.ok(stateMd.trimEnd().endsWith(MARKER_STATE_MERGE_UNAVAILABLE), 'marker last');
  assert.ok(!stateMd.includes('\n...'), 'no blind slice');

  await fs.rm(vault, { recursive: true, force: true });
});

test('state-merge degrade (2): a six-section old state with a 1.4k Current focus plus a huge summary keeps the six required sections byte-identical when the summary alone fits', async () => {
  const vault = makeVault();
  const old = STATE_FM + '# State of play — x\n' + sixSections({ 'Current focus': 'focus word '.repeat(127).trim() });
  assert.ok(old.length > 1500 && old.length < 3000);
  await seedState(vault, old);
  const result = await runChunkTransaction(
    baseArgs(vault),
    baseDeps({
      clock: () => FROZEN, // the old state's stamp is the frozen date; the real clock would age it
      summarizeFn: makeSummarizeFn({ summary: 'summary word '.repeat(300).trim() }),
      updateStateFn: async () => ({ schema_version: 1, ok: false }),
    }),
  );
  assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);
  const stateMd = await readState(vault);
  assert.ok(stateMd.startsWith(old), 'the six required sections are byte-identical');
  assert.ok(stateMd.length <= 3000);
  assert.ok(stateMd.trimEnd().endsWith(MARKER_STATE_MERGE_UNAVAILABLE));
  assert.ok(stateMd.includes(`${UNMERGED_SUMMARY_HEADING}\n`), 'the unmerged heading stays (its section only lost the summary text)');
  await fs.rm(vault, { recursive: true, force: true });
});

test('state-merge clock seam (3): the same effectiveAsOf value, from coversUntil and deps.clock, reaches updateStateFn (with ctx.now) and the degrade branch', async () => {
  const seen = {};
  const vaultA = makeVault();
  const resultA = await runChunkTransaction(
    baseArgs(vaultA, { chunk: makeChunk({ coversUntil: '2027-08-18T00:00:00.000Z' }) }),
    baseDeps({
      clock: () => FROZEN,
      updateStateFn: async (args, ctx) => {
        seen.asOf = args.asOf;
        seen.now = ctx.now?.();
        return { schema_version: 1, ok: true, mergedMd: 'merged', costUsd: 0, tokensIn: 0, tokensOut: 0, llmFailure: false };
      },
    }),
  );
  assert.ok(resultA.committed);
  assert.equal(seen.asOf, FROZEN.toISOString(), 'a year-ahead coversUntil reaches the merge as the frozen instant');
  assert.equal(seen.now?.toISOString(), FROZEN.toISOString(), 'ctx.now returns the txn clock');
  await fs.rm(vaultA, { recursive: true, force: true });

  const vaultB = makeVault();
  await seedState(vaultB, STATE_FM + '# t\n' + sixSections({ 'In flight': '- old one [2026-07-20]\n- fresh [2026-08-18]' }));
  const resultB = await runChunkTransaction(
    baseArgs(vaultB, { chunk: makeChunk({ coversUntil: '2027-08-18T00:00:00.000Z' }) }),
    baseDeps({ clock: () => FROZEN, updateStateFn: async () => ({ schema_version: 1, ok: false }) }),
  );
  assert.ok(resultB.committed);
  const stateB = await readState(vaultB);
  assert.ok(stateB.includes('- fresh [2026-08-18]'), 'the degrade branch ages against the SAME clamped date: a frozen-date stamp survives');
  assert.ok(!stateB.includes('- old one [2026-07-20]'), 'and a 29-day-old stamp is aged');
  await fs.rm(vaultB, { recursive: true, force: true });
});

test('state-merge regressed chunk (4): In-flight units stamped with the frozen date survive a chunk whose coversUntil is 10 days earlier, on both branches', async () => {
  const doc = STATE_FM + '# t\n' + sixSections({ 'In flight': '- a [2026-08-18]\n- b [2026-08-17]' });
  const chunk = makeChunk({ coversUntil: '2026-08-08T00:00:00.000Z' });

  const vaultA = makeVault();
  await seedState(vaultA, doc);
  const a = await runChunkTransaction(
    baseArgs(vaultA, { chunk }),
    baseDeps({ clock: () => FROZEN, updateStateFn: async () => ({ schema_version: 1, ok: false }) }),
  );
  assert.ok(a.committed);
  const stateA = await readState(vaultA);
  assert.ok(stateA.includes('- a [2026-08-18]') && stateA.includes('- b [2026-08-17]'), 'degrade branch: aged_future 0 under a regressed supplied date');
  await fs.rm(vaultA, { recursive: true, force: true });

  const vaultB = makeVault();
  await seedState(vaultB, doc);
  const b = await runChunkTransaction(
    baseArgs(vaultB, { chunk }),
    // the REAL updateState (deps.updateStateFn undefined → default) with a summarizeFn whose merge output keeps the stamps
    baseDeps({ clock: () => FROZEN, updateStateFn: undefined, summarizeFn: makeSummarizeFn({ summary: doc }) }),
  );
  assert.ok(b.committed, `expected committed, got: ${JSON.stringify(b)}`);
  const stateB = await readState(vaultB);
  assert.ok(stateB.includes('- a [2026-08-18]') && stateB.includes('- b [2026-08-17]'), 'LLM branch: the shaping inside updateState keeps them too');
  assert.match(stateB, /^valid_from: 2026-08-18T00:00:00\.000Z$/m, 'stamped by the txn clock through ctx.now');
  await fs.rm(vaultB, { recursive: true, force: true });
});

// ===========================================================================
// Section E — 5b auto-supersede pass (warn-not-throw; commit unaffected).
// ===========================================================================

test('5b: detector hangs past autosupersedeTimeoutMs -> chunk still committed, warn logged', async () => {
  const vault = makeVault();
  const captured = _attachLogCapture();
  try {
    const result = await runChunkTransaction(
      baseArgs(vault, { lane: 'test-lane', chunkingCfg: baseChunkingCfg({ autosupersedeTimeoutMs: 20 }) }),
      baseDeps({
        isAutoSupersedeEnabled: () => true,
        detectContradictions: () => new Promise(() => {}), // never resolves
      }),
    );
    assert.ok(result.committed, `expected committed despite 5b hang, got: ${JSON.stringify(result)}`);
    assert.ok(
      captured.some((l) => l.level === 'warn' && /auto-supersede/i.test(l.msg ?? '')),
      `expected a warn log for the timed-out 5b pass, got: ${JSON.stringify(captured)}`,
    );
  } finally {
    _detachLogCapture();
    await fs.rm(vault, { recursive: true, force: true });
  }
});

test('5b: detector throws -> chunk still committed, warn logged', async () => {
  const vault = makeVault();
  const captured = _attachLogCapture();
  try {
    const result = await runChunkTransaction(
      baseArgs(vault, { lane: 'test-lane' }),
      baseDeps({
        isAutoSupersedeEnabled: () => true,
        detectContradictions: async () => { throw new Error('detector exploded'); },
      }),
    );
    assert.ok(result.committed, `expected committed despite detector throw, got: ${JSON.stringify(result)}`);
    assert.ok(
      captured.some((l) => l.level === 'warn' && /auto-supersede/i.test(l.msg ?? '')),
      `expected a warn log for the failed 5b pass, got: ${JSON.stringify(captured)}`,
    );
  } finally {
    _detachLogCapture();
    await fs.rm(vault, { recursive: true, force: true });
  }
});

test('5b: detector returns detections -> supersede called + digest appended before reindexFn sees the file', async () => {
  const vault = makeVault();
  const chunk = makeChunk();
  const supersedeCalls = [];
  let digestSeenByReindex = false;

  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, lane: 'test-lane', skipStateMerge: true }),
    baseDeps({
      isAutoSupersedeEnabled: () => true,
      detectContradictions: async () => [{ targetId: 'fact-1', supersededBy: 'fact-2', confidence: 0.9, reasoning: 'contradicts' }],
      supersedePoint: async (spArgs) => { supersedeCalls.push(spArgs); },
      reindexFn: async (relPath) => {
        const content = await fs.readFile(path.join(vault, relPath), 'utf8');
        digestSeenByReindex = content.includes('Auto-superseded');
      },
    }),
  );

  assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);
  assert.equal(supersedeCalls.length, 1);
  assert.equal(supersedeCalls[0].id, 'fact-1');
  assert.equal(supersedeCalls[0].supersededBy, 'fact-2');
  assert.equal(digestSeenByReindex, true, 'reindexFn must see the digest already appended to the file (spy order)');

  await fs.rm(vault, { recursive: true, force: true });
});

test('5b: the write that marks a fact as superseded is tried again after a dropped connection', async () => {
  const vault = makeVault();
  const written = [];
  let dropped = false;
  const qdrantClient = {
    setPayload: async (collection, body) => {
      if (!dropped) { dropped = true; throw new Error('other side closed'); }
      written.push([collection, body.points, body.payload.status, body.payload.supersededBy]);
    },
  };
  const result = await runChunkTransaction(
    baseArgs(vault, { lane: 'test-lane', skipStateMerge: true }),
    baseDeps({ // no supersedePoint: the server's own
      qdrantClient, collection: 'facts',
      isAutoSupersedeEnabled: () => true,
      detectContradictions: async () => [{ targetId: 'fact-1', supersededBy: 'fact-2', confidence: 0.9, reasoning: 'contradicts' }],
    }),
  );
  assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);
  assert.equal(dropped, true);
  assert.deepEqual(written, [['facts', ['fact-1'], 'superseded', 'fact-2']]);
  assert.match(await fs.readFile(path.join(vault, result.committed.summaryPath), 'utf8'), /Auto-superseded/);
  await fs.rm(vault, { recursive: true, force: true });
});

test('5b: real detector eligibility gate no-ops when lane/persona are both absent (fast no-op, chunk still committed)', async () => {
  const vault = makeVault();
  // No detectContradictions/supersedePoint override here — this exercises the
  // REAL detectContradictionsInBatch's own eligibility gate (contradiction-
  // batch.mjs's FIRST LINE: `if (!lane && !persona) return [];`), which must
  // short-circuit before any I/O (no userId/qdrant client is supplied either —
  // a real detection attempt would throw without them).
  const result = await runChunkTransaction(
    baseArgs(vault), // lane/persona both null (default)
    baseDeps({ isAutoSupersedeEnabled: () => true }),
  );
  assert.ok(result.committed, `expected committed (gate no-op), got: ${JSON.stringify(result)}`);

  const finalContent = await fs.readFile(path.join(vault, result.committed.summaryPath), 'utf8');
  assert.ok(!finalContent.includes('Auto-superseded'), 'no digest should be appended when the gate no-ops');

  await fs.rm(vault, { recursive: true, force: true });
});

// CI S5 regression pin — seam contract: when the txn args omit `persona`
// (the exact shape the smoke's S5 auto-supersession leg passes: lane='work',
// persona absent), runChunkTransaction must thread `undefined` straight
// through to detectContradictions, NOT a manufactured `null`. The old
// `persona = null` destructure default converted the absent slug into `null`,
// which dedup.mjs's partitionArm (pre-fix) turned into a qdrant `match: {
// value: null }` arm -> 400 Bad Request, warn-swallowed by this same 5b pass
// (container log: "err_message":"Bad Request", "auto-supersede pass failed
// or timed out (non-fatal)"). Pins the DI seam itself, independent of
// dedup.mjs's own T24/T25 pins.
test('5b: DI seam contract — persona threads through as undefined (not null) when txn args omit it and lane is set (CI S5 regression pin)', async () => {
  const vault = makeVault();
  let capturedOpts = null;

  const args = baseArgs(vault, { lane: 'work' });
  delete args.persona; // simulate a caller that truly omits the key, not one that passes null/undefined explicitly

  const result = await runChunkTransaction(
    args,
    baseDeps({
      isAutoSupersedeEnabled: () => true,
      detectContradictions: async (text, opts) => { capturedOpts = opts; return []; },
    }),
  );

  assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);
  assert.ok(capturedOpts, 'detectContradictions spy must have been called (lane is truthy, so the eligibility gate must not no-op)');
  assert.equal(capturedOpts.lane, 'work');
  assert.equal(
    capturedOpts.persona,
    undefined,
    'REGRESSION PIN (CI S5): persona must thread through as undefined, not a manufactured null default',
  );

  await fs.rm(vault, { recursive: true, force: true });
});

// Spec R4 (model migration Phase B): with UM_AUTOSUPERSEDE_THRESHOLD unset, the chunk
// transaction passes judgeThreshold undefined, so the detector applies its own provider-
// resolved default (τ* 0.85 on openai). A manufactured number here would pin every provider
// to one value. Set, the env value is passed as a number. It is parsed as the in-band path
// parses it (supersede.mjs judgeThresholdOverride), so a malformed value cannot make the two
// paths disagree: blank or non-numeric → undefined (the default), never NaN or 0.
test('5b: judgeThreshold threads through as undefined when UM_AUTOSUPERSEDE_THRESHOLD is unset or malformed, and as its number when set', async () => {
  const saved = process.env.UM_AUTOSUPERSEDE_THRESHOLD;
  const seen = [];
  try {
    for (const value of [undefined, '0.9', ' ', 'abc', '0.1garbage']) {
      if (value === undefined) delete process.env.UM_AUTOSUPERSEDE_THRESHOLD; else process.env.UM_AUTOSUPERSEDE_THRESHOLD = value;
      const vault = makeVault();
      const result = await runChunkTransaction(
        baseArgs(vault, { lane: 'work' }),
        baseDeps({
          isAutoSupersedeEnabled: () => true,
          detectContradictions: async (text, opts) => { seen.push(opts); return []; },
        }),
      );
      assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);
      await fs.rm(vault, { recursive: true, force: true });
    }
  } finally {
    if (saved === undefined) delete process.env.UM_AUTOSUPERSEDE_THRESHOLD; else process.env.UM_AUTOSUPERSEDE_THRESHOLD = saved;
  }
  assert.equal(seen.length, 5);
  assert.equal(seen[4].judgeThreshold, undefined, 'partly numeric → undefined (parseFloat would read 0.1)');
  assert.equal('judgeThreshold' in seen[0], true, 'the key is passed');
  assert.equal(seen[0].judgeThreshold, undefined, 'unset → undefined, so the detector default applies');
  assert.equal(seen[1].judgeThreshold, 0.9);
  assert.equal(seen[2].judgeThreshold, undefined, 'whitespace → undefined (Number(" ") would be 0: supersede at any confidence)');
  assert.equal(seen[3].judgeThreshold, undefined, 'non-numeric → undefined (Number("abc") would be NaN: never supersede)');
});

// The same class for the retrieval cosine override: whitespace must not become 0 (retrieve every
// candidate) nor 'abc' NaN (retrieve none). Blank or non-numeric → undefined, the detector's 0.45.
test('5b: retrievalThreshold is undefined when UM_AUTOSUPERSEDE_RETRIEVAL_THRESHOLD is unset or malformed, and its number when set', async () => {
  const saved = process.env.UM_AUTOSUPERSEDE_RETRIEVAL_THRESHOLD;
  const seen = [];
  try {
    for (const value of [undefined, '0.5', ' ', 'abc', '0.1garbage']) {
      if (value === undefined) delete process.env.UM_AUTOSUPERSEDE_RETRIEVAL_THRESHOLD; else process.env.UM_AUTOSUPERSEDE_RETRIEVAL_THRESHOLD = value;
      const vault = makeVault();
      const result = await runChunkTransaction(
        baseArgs(vault, { lane: 'work' }),
        baseDeps({
          isAutoSupersedeEnabled: () => true,
          detectContradictions: async (text, opts) => { seen.push(opts.retrievalThreshold); return []; },
        }),
      );
      assert.ok(result.committed, `expected committed, got: ${JSON.stringify(result)}`);
      await fs.rm(vault, { recursive: true, force: true });
    }
  } finally {
    if (saved === undefined) delete process.env.UM_AUTOSUPERSEDE_RETRIEVAL_THRESHOLD; else process.env.UM_AUTOSUPERSEDE_RETRIEVAL_THRESHOLD = saved;
  }
  assert.deepEqual(seen, [undefined, 0.5, undefined, undefined, undefined]);
});

// ===========================================================================
// Section F — per-chunk cost telemetry.
// ===========================================================================

test('per-chunk cost: telemetry file incremented after success', async () => {
  const vault = makeVault();
  const result = await runChunkTransaction(
    baseArgs(vault),
    baseDeps({ summarizeFn: makeSummarizeFn({ costUsd: 0.01 }) }),
  );
  assert.ok(result.committed);

  const today = new Date().toISOString().slice(0, 10);
  const costFile = path.join(vault, '.telemetry', `${today}-${PROJECT}.count`);
  const spent = parseFloat(await fs.readFile(costFile, 'utf8'));
  assert.ok(Math.abs(spent - 0.01) < 1e-9, `expected ~0.01, got ${spent}`);

  await fs.rm(vault, { recursive: true, force: true });
});

test('per-chunk cost: pre-check stops when cap already reached (stopped:cost_cap, nothing consumed)', async () => {
  const vault = makeVault();
  const today = new Date().toISOString().slice(0, 10);
  const telemetryDir = path.join(vault, '.telemetry');
  await fs.mkdir(telemetryDir, { recursive: true });
  await fs.writeFile(path.join(telemetryDir, `${today}-${PROJECT}.count`), '0.50');

  let summarizeCalls = 0;
  const result = await runChunkTransaction(
    baseArgs(vault, { config: baseConfig({ cost_cap_usd_per_day_per_project: 0.50 }) }),
    baseDeps({ summarizeFn: async () => { summarizeCalls += 1; return { summary: 'x', costUsd: 0, tokensIn: 0, tokensOut: 0 }; } }),
  );

  assert.deepEqual(result, { stopped: { reason: 'cost_cap' } });
  assert.equal(summarizeCalls, 0);

  await fs.rm(vault, { recursive: true, force: true });
});

// ===========================================================================
// Section G — §4.1 last_turn_iso max-persist rule.
// ===========================================================================

test('last_turn_iso max-persist: prevCursor NEWER than chunk.coversUntil keeps the newer value', async () => {
  const vault = makeVault();
  const chunk = makeChunk({ coversUntil: '2026-08-10T00:01:00.000Z' });
  const prevCursor = { last_turn_iso: '2026-08-12T00:00:00.000Z' }; // newer than the chunk's own coversUntil
  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, prevCursor }),
    baseDeps(),
  );
  assert.ok(result.committed);
  assert.equal(result.committed.nextCursor.last_turn_iso, '2026-08-12T00:00:00.000Z');
  await fs.rm(vault, { recursive: true, force: true });
});

test('last_turn_iso max-persist: chunk.coversUntil newer than prevCursor advances the watermark', async () => {
  const vault = makeVault();
  const chunk = makeChunk({ coversUntil: '2026-08-14T00:00:00.000Z' });
  const prevCursor = { last_turn_iso: '2026-08-10T00:00:00.000Z' };
  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, prevCursor }),
    baseDeps(),
  );
  assert.ok(result.committed);
  assert.equal(result.committed.nextCursor.last_turn_iso, '2026-08-14T00:00:00.000Z');
  await fs.rm(vault, { recursive: true, force: true });
});

test('last_turn_iso max-persist: null/absent prevCursor falls back to chunk.coversUntil', async () => {
  const vault = makeVault();
  const chunk = makeChunk({ coversUntil: '2026-08-11T00:00:00.000Z' });
  const result = await runChunkTransaction(
    baseArgs(vault, { chunk, prevCursor: null }),
    baseDeps(),
  );
  assert.ok(result.committed);
  assert.equal(result.committed.nextCursor.last_turn_iso, '2026-08-11T00:00:00.000Z');
  await fs.rm(vault, { recursive: true, force: true });
});

// ===========================================================================
// #314 S28 — the write-ahead reindex repair record (spec D7, §4.2.1a): one
// state/<p>/pending-reindex/<summaryId>.json per summary whose reindex is not
// yet confirmed, written after the summary's durable rename and before the
// cursor advances, removed only by the transaction's own successful step 7.
// ===========================================================================

const entryDirFor = (vault, project = PROJECT) => path.join(vault, 'state', project, 'pending-reindex');
const entryFileFor = (vault, id, project = PROJECT) => path.join(entryDirFor(vault, project), `${id}.json`);
const exists = (p) => fs.stat(p).then(() => true, () => false);

test('S28 #314 (order): the entry is on disk before the cursor advances, survives a crash before the reindex, and goes once the transaction’s own reindex succeeds', async () => {
  const vault = makeVault();
  const chunk = makeChunk();
  const id = computeId(PROJECT, chunk);
  // A cursor_write failure happens after the entry was written: the entry is already there.
  await fs.mkdir(cursorPath(vault) + '.tmp', { recursive: true });
  const failed = await runChunkTransaction(baseArgs(vault, { chunk, skipStateMerge: true }), baseDeps());
  assert.equal(failed.failed?.stage, 'cursor_write');
  const entry = JSON.parse(await fs.readFile(entryFileFor(vault, id), 'utf8'));
  assert.equal(entry.summary_path, `sessions/${PROJECT}/${id}.md`);
  assert.ok(!Number.isNaN(Date.parse(entry.since)), 'since is a parseable time');
  // A crash between the cursor advance and the reindex: at reindex time the entry and the advanced cursor are both on disk.
  await fs.rm(cursorPath(vault) + '.tmp', { recursive: true, force: true });
  let atReindex = null;
  const committed = await runChunkTransaction(baseArgs(vault, { chunk, skipStateMerge: true }), baseDeps({
    reindexFn: async () => { atReindex = { entry: await exists(entryFileFor(vault, id)), cursor: await exists(cursorPath(vault)) }; },
  }));
  assert.ok(committed.committed, JSON.stringify(committed));
  assert.deepEqual(atReindex, { entry: true, cursor: true });
  assert.equal(await exists(entryFileFor(vault, id)), false, 'the successful step 7 removed it');
  await fs.rm(vault, { recursive: true, force: true });
});

test('S28 #314 (pending_write): a failed entry write returns pending_write with the cursor unmoved; a failed reindex keeps the entry, which buildLayers reads as repair_since', async () => {
  const vault = makeVault();
  const chunk = makeChunk();
  const id = computeId(PROJECT, chunk);
  // A FILE where the entry directory belongs: the entry write fails.
  await fs.mkdir(path.join(vault, 'state', PROJECT), { recursive: true });
  await fs.writeFile(entryDirFor(vault), 'not a directory');
  const blocked = await runChunkTransaction(baseArgs(vault, { chunk, skipStateMerge: true }), baseDeps());
  assert.equal(blocked.failed?.stage, 'pending_write', JSON.stringify(blocked));
  assert.equal(await exists(cursorPath(vault)), false, 'the cursor did not move');

  await fs.rm(entryDirFor(vault), { force: true });
  const unindexed = await runChunkTransaction(baseArgs(vault, { chunk, skipStateMerge: true }), baseDeps({
    reindexFn: async () => { throw new Error('mem0 unavailable'); },
    retryDelaysMs: [0, 0, 0],
    retryJitterMaxMs: 0,
  }));
  assert.equal(unindexed.failed?.stage, 'reindex');
  const listed = await listPendingReindex({ vaultDir: vault, project: PROJECT });
  assert.deepEqual(listed.map((e) => [e.id, e.summary_path]), [[id, `sessions/${PROJECT}/${id}.md`]], 'a failed reindex keeps the entry');

  // Round trip into buildLayers (a raw file makes the project a layer).
  const rawDir = path.join(vault, 'captures', PROJECT, 'raw');
  await fs.mkdir(rawDir, { recursive: true });
  await fs.writeFile(path.join(rawDir, '2026-08-10.md'), 'x');
  const { layers } = await buildLayers({ vaultDir: vault, config: { min_transcript_bytes: 500 } });
  assert.equal(layers[PROJECT].repair_since, new Date(listed[0].sinceMs).toISOString());
  // An unparseable since resolves in the alerting direction.
  await fs.writeFile(entryFileFor(vault, id), JSON.stringify({ summary_path: listed[0].summary_path, since: 'garbage' }));
  const again = await buildLayers({ vaultDir: vault, config: { min_transcript_bytes: 500 } });
  assert.equal(again.layers[PROJECT].repair_hours, 'Infinity');
  await fs.rm(vault, { recursive: true, force: true });
});

test('S28 #314 (handler): a manual reindex outside a checkpoint leaves entries alone — POST /api/reindex, reindexDoc and cli/reindex.mjs never touch them', async () => {
  // POST /api/reindex is inlined and calls the module-level memory, so it cannot run end to end
  // here (r1-review-fixes.test.mjs pins its retry wrap the same way); the property is that no
  // path outside a checkpoint's lock references the entry module at all.
  const src = await fs.readFile(new URL('../mem0-mcp-http.mjs', import.meta.url), 'utf8');
  const routeStart = src.indexOf("url.pathname === '/api/reindex' && req.method === 'POST'");
  const route = src.slice(routeStart, src.indexOf("url.pathname === '/api/append-turn'", routeStart));
  assert.ok(routeStart >= 0 && route.length > 500, 'found the inline /api/reindex route');
  const fnStart = src.indexOf('async function reindexDoc(');
  assert.ok(fnStart >= 0, 'found reindexDoc');
  const reindexDocSrc = src.slice(fnStart, src.indexOf('\n}\n', fnStart));
  const cli = await fs.readFile(new URL('../../cli/reindex.mjs', import.meta.url), 'utf8');
  for (const [label, text] of [['POST /api/reindex', route], ['reindexDoc', reindexDocSrc], ['cli/reindex.mjs', cli]]) {
    assert.doesNotMatch(text, /pending-reindex|PendingReindex/, `${label} must not touch repair entries — only a checkpoint, under its lock, does`);
  }
});
