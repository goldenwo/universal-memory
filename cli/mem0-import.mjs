/**
 * cli/mem0-import.mjs — curated mem0 → UM fact importer (orchestrator).
 *
 * A kept, re-runnable migration + recovery tool (sibling to reindex.mjs). Four stages:
 *   --dump   read a hand-saved mem0 export (JSONL) → canonical {mem0_id, text}[] + completeness preflight
 *   --judge  LLM keep/drop classification → versioned manifest.jsonl + review.md (STOP for operator)
 *   --apply  fail-closed preflights → per-keeper skip/embed/lane-classify/delete-by-mem0_id-then-add
 *
 * Pure logic lives in cli/lib/mem0-import-judge.mjs + cli/lib/mem0-import-manifest.mjs.
 * Spec: docs/plans/2026-06-27-mem0-import-spec.md. Plan: docs/plans/2026-06-27-mem0-import-plan.md.
 */

import { promises as fs, existsSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import { judgeFacts } from './lib/mem0-import-judge.mjs';
import {
  serializeManifest,
  parseManifest,
  mergeUserEdits,
  validateManifest,
  renderReviewMd,
  countKeepers,
  buildImportMetadata,
  isUndecided,
  HOW_TO_DECIDE,
} from './lib/mem0-import-manifest.mjs';
import { umAdd } from '../server/lib/add.mjs';
import { createOpenAiClient, defaults as openaiDefaults, requestParams } from '../server/lib/provider/openai.mjs';
import { embed } from '../server/lib/embed.mjs';
import { classifyLane } from '../server/lib/lane-classifier.mjs';
import { getRealClient } from '../server/lib/qdrant-client-resolver.mjs';

export function md5(s) {
  return createHash('md5').update(s).digest('hex');
}

export function parseArgs(argv) {
  const out = { stage: null, workdir: null, manifest: null, source: null, yes: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--dump') out.stage = 'dump';
    else if (a === '--judge') out.stage = 'judge';
    else if (a === '--apply') out.stage = 'apply';
    else if (a === '--workdir') out.workdir = argv[++i];
    else if (a === '--manifest') out.manifest = argv[++i];
    else if (a === '--source') out.source = argv[++i];
    else if (a === '--yes') out.yes = true;
  }
  return out;
}

// Walk up from `dir` (or its nearest existing ancestor) to find a git repo root.
function findRepoRoot(dir) {
  let cur = path.resolve(dir);
  while (!existsSync(cur) && path.dirname(cur) !== cur) cur = path.dirname(cur);
  while (true) {
    if (existsSync(path.join(cur, '.git'))) return cur;
    const parent = path.dirname(cur);
    if (parent === cur) return null;
    cur = parent;
  }
}

// PRIVACY GUARD (spec §6/§2): the working dir holds the operator's PERSONAL facts
// (dump + manifest). Refuse to write it under any git repo tree, where a stray
// `git add -A` could commit it. The default workdir lives in the home dir; this guard
// also catches an operator who points --workdir into a repo. `.mem0-import/` is also
// gitignored as a backstop.
function assertWorkdirSafe(workdir) {
  const abs = path.resolve(workdir);
  const repoRoot = findRepoRoot(abs);
  if (repoRoot) {
    const rel = path.relative(repoRoot, abs);
    if (rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel))) {
      throw new Error(
        `mem0-import: refusing to write the personal-fact workdir under a git repo tree (${repoRoot}). ` +
          `Pass --workdir <path outside the repo>, e.g. ${path.join(os.homedir(), '.um', 'mem0-import')}.`,
      );
    }
  }
}

// Source = a hand-saved JSONL export of mem0-pi facts (produced out-of-band via the
// mem0-pi memory_list MCP tool / getAll). Each line: {id, memory} (mem0's shape) OR
// {mem0_id, text}. Canonicalize to {mem0_id, text}; persist mem0-dump.jsonl. The COUNT
// is the corroboration boundary — the operator must confirm it equals mem0's total
// before any decommission (one-way migration).
export async function runDump({ source, workdir }) {
  assertWorkdirSafe(workdir);
  const raw = await fs.readFile(source, 'utf8');
  const records = raw
    .split('\n')
    .filter((l) => l.trim() !== '')
    .map((l) => {
      const o = JSON.parse(l);
      const mem0_id = o.mem0_id ?? o.id;
      const text = o.text ?? o.memory ?? '';
      if (!mem0_id || !text) throw new Error(`dump: row missing id/text: ${l.slice(0, 80)}`);
      return { mem0_id: String(mem0_id), text: String(text) };
    });
  await fs.mkdir(workdir, { recursive: true });
  await fs.writeFile(path.join(workdir, 'mem0-dump.jsonl'), records.map((r) => JSON.stringify(r)).join('\n') + '\n');
  console.log(`[dump] ${records.length} facts from ${source} -> ${path.join(workdir, 'mem0-dump.jsonl')}`);
  console.log(`[dump] COMPLETENESS: confirm ${records.length} == mem0-pi's total (memory_list) before decommissioning mem0.`);
  return { records, count: records.length };
}

// A manifest that is there but not valid (a slip in a hand edit) throws, before any paid call: taking
// it for none would judge every fact again and overwrite the operator's decisions. An empty file, as
// a write cut short leaves, holds no decisions and counts as none.
async function readExistingManifest(p) {
  let text;
  try {
    text = await fs.readFile(p, 'utf8');
  } catch (e) {
    if (e.code === 'ENOENT') return [];
    throw e;
  }
  if (text.trim() === '') return [];
  return validateManifest(parseManifest(text).rows);
}

// An SDK error often says only "Connection error."; what went wrong is in its cause. A message can
// be a whole error page, or name a URL with a password in it: each is cut short, without the password.
function withCauses(err) {
  const chain = new Set();
  for (let e = err; e && !chain.has(e); e = e.cause) chain.add(e);
  return [...chain]
    .map((e) => String(e.message || e.code || e).replace(/\/\/[^/?#\s]*@/g, '//').slice(0, 300))
    .join(': ');
}

// Build the prod LLM invoke (the facts model by default). Injected as a seam in tests;
// opts.client replaces the OpenAI client. Params go through the provider's requestParams so
// a model without temperature 0 (the luna models) is not sent one (2026-10-23 migration).
export function makeJudgeInvoke(env, { client: providedClient } = {}) {
  return async (system, user) => {
    // Without a key the SDK would take the process's own, which is not the env this was given.
    // Checked at the call, so a run with nothing left to ask needs no key.
    if (!providedClient && !env.OPENAI_API_KEY) throw new Error('OPENAI_API_KEY is not set');
    const client = providedClient ?? await createOpenAiClient(env.OPENAI_API_KEY);
    const model = env.UM_IMPORT_JUDGE_MODEL || env.UM_FACTS_MODEL || openaiDefaults.factsModel;
    const resp = await client.chat.completions.create({
      ...requestParams(model, { temperature: 0 }),
      response_format: { type: 'json_object' },
      messages: [
        { role: 'system', content: system },
        { role: 'user', content: user },
      ],
    });
    return {
      content: resp.choices?.[0]?.message?.content ?? '',
      usage: { tokensIn: resp.usage?.prompt_tokens ?? 0, tokensOut: resp.usage?.completion_tokens ?? 0 },
    };
  };
}

// Stage 2: judge keep/drop, merge over any existing (operator-edited) manifest, write
// the versioned manifest + review.md, then STOP. A cost-gate guards the LLM spend.
// Resume: a record already decided (by a verdict or by the operator, see isUndecided) is
// carried forward verbatim, never re-judged (no re-spend). Undecided rows ARE re-judged.
// The judge returns no `text`, so it is joined back to each record's text.
export async function runJudge({ records, workdir, invoke, yes = false }) {
  assertWorkdirSafe(workdir);
  await fs.mkdir(workdir, { recursive: true });
  const manifestPath = path.join(workdir, 'manifest.jsonl');
  const existing = await readExistingManifest(manifestPath);
  const existingById = new Map(existing.map((r) => [r.mem0_id, r]));
  const decidedIds = new Set(existing.filter((r) => !isUndecided(r)).map((r) => r.mem0_id));

  if (!yes) {
    const todo = records.filter((r) => !decidedIds.has(r.mem0_id)).length;
    console.log(`[judge] COST: ~${todo} LLM classification calls (batched). Re-run with --yes to proceed.`);
    return { skipped: true };
  }

  const textById = new Map(records.map((r) => [r.mem0_id, r.text]));
  const onError = (err, ids) => console.error(`[judge] FAILED: no verdict for ${ids.length} fact(s): ${withCauses(err)}`);
  const judged = await judgeFacts(records, { invoke, alreadyJudged: decidedIds, onError });
  const freshById = new Map(judged.map((r) => [r.mem0_id, { ...r, text: textById.get(r.mem0_id) ?? '' }]));

  // Record-order manifest: carry decided rows from `existing`, take fresh rows otherwise;
  // mergeUserEdits is the authoritative final "operator decision wins" pass.
  const rows = records.map((r) => (decidedIds.has(r.mem0_id) ? existingById.get(r.mem0_id) : freshById.get(r.mem0_id)));
  const merged = mergeUserEdits(rows, existing);
  validateManifest(merged);
  await fs.writeFile(manifestPath, serializeManifest(merged));
  await fs.writeFile(path.join(workdir, 'review.md'), renderReviewMd(merged));
  const kept = countKeepers(merged);
  const undecided = merged.filter(isUndecided).length;
  if (undecided) {
    console.error(`[judge] INCOMPLETE: ${undecided} of ${merged.length} facts have no verdict. What was judged is saved in the manifest. ${HOW_TO_DECIDE}`);
  } else {
    console.log(`[judge] manifest + review written. kept ${kept}. STOP -- review review.md, edit manifest.jsonl, then --apply.`);
  }
  return { kept, undecided, manifestPath };
}

// Reusable guard for an eval/scratch collection name (never write the live import there).
function isScratchCollection(name) {
  return /^eval_/.test(name) || (name !== 'memories' && /scratch|test/i.test(name));
}

// All --apply preflights fail CLOSED (throw) before any write. Stamp read + a probe
// embed are injected as seams (readStampFn, embedFn) so this is unit-testable offline.
export async function runApplyPreflights({ env, memory, rows, readStampFn, embedFn }) {
  // 1. MEM0_USER_ID required -- NO 'test-user' fallback (would strand the corpus
  //    in a partition the live server never reads).
  const userId = env.MEM0_USER_ID;
  if (!userId) throw new Error("--apply: MEM0_USER_ID is required (refusing reindex's test-user fallback)");

  // 2. Target guard -- never write the live import into a scratch/eval collection.
  const collection = memory.config.vectorStore.config.collectionName;
  if (isScratchCollection(collection)) {
    throw new Error(`--apply: refusing to write to scratch/eval collection '${collection}'`);
  }

  // 3. Manifest validation (fail-closed). An undecided fact is stored as keep:false, so going
  //    on would delete its earlier import as if the operator had dropped it.
  validateManifest(rows);
  const undecided = rows.filter(isUndecided);
  if (undecided.length) {
    throw new Error(`--apply: nothing written: ${undecided.length} fact(s) have no verdict, the first is ${undecided[0].mem0_id}. ${HOW_TO_DECIDE}`);
  }

  // 4. Embedding-stamp gate -- the importer's actual provider/model/dim (from a probe
  //    embed) must match the collection's stamp, else vectors land in a foreign space.
  //    A null stamp (fresh/unstamped collection) is allowed with a warning.
  const stamp = await readStampFn({ memory });
  const probe = await embedFn('_um_import_stamp_probe');
  if (!stamp) {
    console.warn(`[apply] WARN: collection '${collection}' has no embedding stamp (fresh collection assumed).`);
  } else if (stamp.provider !== probe.provider || stamp.model !== probe.model || stamp.dim !== probe.vector.length) {
    throw new Error(
      `--apply: embedding mismatch: collection stamp ${stamp.provider}/${stamp.model}/${stamp.dim} ` +
        `vs importer ${probe.provider}/${probe.model}/${probe.vector.length}`,
    );
  }
  return { userId, collection };
}

const importFilter = (userId, mem0_id) => ({
  must: [
    { key: 'userId', match: { value: userId } },
    { key: 'mem0_id', match: { value: mem0_id } },
  ],
});

// qdrant can transiently 5xx — most notably right after a collection is created, while
// a shard is not yet `Active` ("Failed to apply operation to at least one Active replica
// ... Please retry"), or on a brief network blip. The raw-qc ops below (delete-by-filter,
// scroll, count) are all idempotent, so retry transients a few times with linear backoff
// and surface anything non-transient (4xx, 404 missing-collection) immediately. Mirrors
// the eval settle loop's transient tolerance (#19, memory-quality-eval.mjs).
const TRANSIENT_QDRANT_RE = /please retry|Active.*replica|Service internal error|fetch failed|ECONNRESET|ECONNREFUSED|socket hang up|network/i;
export function isTransientQdrant(e) {
  if (!e) return false;
  if (typeof e.status === 'number' && e.status >= 500) return true;
  return TRANSIENT_QDRANT_RE.test(`${e.message ?? ''} ${e?.data?.status?.error ?? ''}`);
}
export async function withQdrantRetry(fn, { attempts = 5, baseMs = 200, sleep = (ms) => new Promise((r) => setTimeout(r, ms)) } = {}) {
  for (let i = 0; ; i++) {
    try {
      return await fn();
    } catch (e) {
      if (!isTransientQdrant(e) || i >= attempts - 1) throw e;
      await sleep(baseMs * (i + 1));
    }
  }
}

// Ensure the target collection exists before runApplyWrite's raw-qc ops. mem0ai
// creates the collection only via an un-awaited constructor init race
// (`this.initialize().catch()` in node_modules/mem0ai qdrant store); its vector-store
// ops don't await it — only the Memory-level public methods do (`_ensureInitialized`).
// The raw qc.delete/scroll/count below bypass that guard, so on a fresh target
// collection (a clean Pi `memories`, a rehearsal collection, or the scratch test
// collection) the first op 404s. Mirror the eval harness's "ensureCollection BEFORE
// operate (avoid auto-create race)" remedy: create it non-destructively with mem0ai's
// own params (Cosine; dim from a probe embed so it is provider-agnostic and matches
// what umAdd will write). Race-tolerant: if createCollection throws because mem0ai's
// background init won the race, re-check existence and swallow.
export async function ensureImportCollection({ qc, collection, embedFn }) {
  const exists = async () => (await qc.getCollections()).collections.some((c) => c.name === collection);
  if (await exists()) return false;
  const { vector } = await embedFn('_um_import_collection_probe');
  try {
    await qc.createCollection(collection, { vectors: { size: vector.length, distance: 'Cosine' } });
    return true;
  } catch (e) {
    if (await exists()) return false; // lost the create race to mem0ai's background init
    // After a reindex the name is an alias, which the collection list does not show.
    if (/alias with the same name already exists/i.test(e?.data?.status?.error ?? '')) return false;
    throw e;
  }
}

// Stage 3 write loop. Drives the FULL manifest so operator drops are reconciled (not
// just keepers added). Per keeper: skip-if-unchanged (payload.hash == md5(text), 0
// embeds) else embed -> lane-classify -> delete-by-mem0_id -> umAdd(infer:false,
// _systemMigration:true). Delete-then-add keyed on mem0_id gives true idempotency.
export async function runApplyWrite({ memory, qc, collection, userId, rows, importedAt }) {
  // 0. Ensure the collection exists (the raw-qc ops below bypass mem0ai's init guard).
  await ensureImportCollection({ qc, collection, embedFn: (t) => embed(t) });

  // 1. Reconcile drops: delete any prior point for a keep:false row (no-op if absent).
  for (const r of rows.filter((x) => x.keep === false)) {
    await withQdrantRetry(() => qc.delete(collection, { wait: true, filter: importFilter(userId, r.mem0_id) }));
  }

  let written = 0;
  let skippedUnchanged = 0;
  let failed = 0;
  for (const r of rows.filter((x) => x.keep === true)) {
    try {
      // skip-if-unchanged FIRST (no embed): existing point with matching hash -> skip.
      const existing = await withQdrantRetry(() => qc.scroll(collection, { filter: importFilter(userId, r.mem0_id), with_payload: true, limit: 1 }));
      const cur = existing.points?.[0];
      if (cur && cur.payload?.hash === md5(r.text)) {
        skippedUnchanged++;
        continue;
      }
      // else: embed once -> classify lane from that vector -> delete prior -> add fresh.
      const { vector } = await embed(r.text);
      const { lane } = await classifyLane(vector);
      await withQdrantRetry(() => qc.delete(collection, { wait: true, filter: importFilter(userId, r.mem0_id) }));
      await umAdd({
        memory,
        text: r.text,
        userId,
        infer: false,
        _systemMigration: true,
        surface: 'mem0-import',
        metadata: { ...buildImportMetadata({ mem0_id: r.mem0_id, category: r.category, importedAt }), ...(lane ? { lane } : {}) },
        _qdrantClient: qc,
      });
      written++;
    } catch (e) {
      failed++;
      console.error(`[apply] FAILED mem0_id=${r.mem0_id}: ${e.message} (safe to re-run --apply)`);
    }
  }

  // Post-write assertion (userId-scoped): #points with surfaces 'mem0-import' == #keepers.
  const keepers = rows.filter((x) => x.keep === true).length;
  const counted = await withQdrantRetry(() => qc.count(collection, {
    exact: true,
    filter: { must: [{ key: 'userId', match: { value: userId } }, { key: 'surfaces', match: { value: 'mem0-import' } }] },
  }));
  if (counted.count !== keepers) {
    throw new Error(`[apply] count assertion failed: ${counted.count} mem0-import points != ${keepers} keepers (after reconcile)`);
  }
  console.log(
    `[apply] written ${written} / skipped-unchanged ${skippedUnchanged} / dropped ${rows.filter((x) => !x.keep).length} / failed ${failed}; count ${counted.count}`,
  );
  return { written, skippedUnchanged, failed, count: counted.count };
}

// CLI dispatch. Packages are installed in server/ only, so this file imports none by name: its OpenAI
// and Qdrant clients come from server/lib. The apply path's heavy modules are dynamic-imported, so the
// stage functions can be imported for testing without them.
export async function main(argv = process.argv.slice(2), env = process.env) {
  const args = parseArgs(argv);
  // Default workdir is OUTSIDE the repo (private; holds the operator's personal facts).
  const workdir = args.workdir || path.join(os.homedir(), '.um', 'mem0-import');

  if (args.stage === 'dump') {
    await runDump({ source: args.source, workdir });
  } else if (args.stage === 'judge') {
    const dump = await fs.readFile(path.join(workdir, 'mem0-dump.jsonl'), 'utf8');
    const records = dump.split('\n').filter((l) => l.trim() !== '').map((l) => JSON.parse(l));
    const { undecided } = await runJudge({ records, workdir, invoke: makeJudgeInvoke(env), yes: args.yes });
    if (undecided) process.exitCode = 1;
  } else if (args.stage === 'apply') {
    const { createMemoryInstance } = await import('./reindex.mjs');
    const { readStamp } = await import('../server/lib/embedding-stamp.mjs');
    const collection = env.QDRANT_COLLECTION || 'memories';
    const memory = await createMemoryInstance({ env, collection });
    const qc = await getRealClient(memory);
    const { rows } = parseManifest(await fs.readFile(args.manifest || path.join(workdir, 'manifest.jsonl'), 'utf8'));
    const { userId } = await runApplyPreflights({ env, memory, rows, readStampFn: readStamp, embedFn: (t) => embed(t) });
    if (!args.yes) {
      console.log(`[apply] would write ${rows.filter((r) => r.keep).length} keepers to '${collection}' as userId=${userId}. Re-run with --yes.`);
      return;
    }
    await runApplyWrite({ memory, qc, collection, userId, rows, importedAt: new Date().toISOString() });
  } else {
    console.log('usage: mem0-import (--dump --source <jsonl> | --judge [--yes] | --apply [--manifest <path>] [--yes]) [--workdir <dir>]');
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch((e) => {
    console.error(e);
    process.exit(1);
  });
}
