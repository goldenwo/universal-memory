/**
 * cli/reindex.mjs — Reindex CLI host module (multi-phase pipeline).
 *
 * Spec ref: §6.3 (stamp-then-swap ordering), §6.4 (state schema), §6.5 (phase
 * pipeline). The CLI walks the user through a 7-phase reindex (validate →
 * snapshot → rebuild → stamp → swap → verify → report) with checkpointed
 * resumability. Each phase advances `phase_completed` exactly once and writes
 * the full updated state atomically (single writeCheckpoint call per phase
 * boundary) so a crash leaves the checkpoint either fully at phase N or fully
 * at phase N+1, never torn.
 *
 * DE9 lands phase 1 (validate). DE10 adds phase 2 (snapshot) and phase 3
 * (rebuild). DE11 adds phases 4-7 (stamp → swap → verify → report). Each phase
 * exports a `runPhaseN*` function with explicit dependency injection so phases
 * can be unit-tested in isolation without touching real Qdrant, the live
 * server, or the user's vault.
 *
 * Phase 1 (validate) — three pre-flight gates before the operator commits to
 * reindexing:
 *   1. Stamp-vs-env mismatch gate — refuse if the active stamp already matches
 *      env (`UM_EMBEDDING_PROVIDER`/`UM_EMBEDDING_MODEL`); reindex would be a
 *      no-op (test 2).
 *   2. Server gate — refuse unless nothing listens where MEM0_MCP_PORT says the
 *      server is: what it saves during a run can be lost. Repeated on --resume
 *      and before phase 5. `--no-server-probe` skips it.
 *   3. Estimate-and-confirm gate — print {entries, tokens, cost_usd} and (in
 *      interactive mode) prompt before proceeding so operators see the cost
 *      before any embedding API calls (test 6).
 *
 * Phase 2 (snapshot) — enumerate the entries to rebuild. Walks the configured
 * vault for `.md` files (file-backed entries) AND queries the source Qdrant
 * collection for fact-only payloads (entries without a vault file). Writes
 * `state.snapshot = { vault_paths, fact_ids }` atomically with phase_completed=2
 * so a crash either replays the snapshot or skips it cleanly. DE12's e2e test
 * exercises this path; DE10 ships the implementation alongside the phase 3
 * tests so the snapshot dependency is in place before phase 3's resume tests.
 *
 * Phase 3 (rebuild) — write every snapshot entry into the new collection with a
 * fresh embedding: a vault doc as the server indexes it, a fact-only entry as the
 * same point (id and payload unchanged). Three rules govern the rebuild loop:
 *   • Resume-safe: entries already in `state.processed_ids` are skipped on
 *     replay. The CLI tolerates being re-run after a crash without re-embedding
 *     completed entries (the dominant cost driver).
 *   • Rate-limit retries: on `PROVIDER_RATELIMIT` class errors, retry with
 *     exponential backoff up to `maxRetries`. On exhaustion, write a checkpoint
 *     and surface the error with `--resume` instructions so the operator can
 *     wait for quota recovery and continue from the last good entry.
 *   • Atomic phase-advance (Adv-4 contract): the FINAL entry's
 *     `state.processed_ids.push(id)` AND `state.phase_completed = 3` MUST be
 *     persisted in the SAME `checkpoint.write(state)` call. A naive
 *     "push-then-record-then-write-twice" pattern opens a crash window where
 *     phase 3 finishes but phase_completed stays at 2 — `--resume` then re-runs
 *     the entire phase from scratch (idempotent on processed_ids, but expensive).
 *
 * Phase 4 (stamp) — write the new embedding stamp into the NEW Qdrant
 * collection BEFORE the alias swap. Per spec §6.3 (Round-4 Adv-1 ordering
 * correctness), the stamp lands in `target_collection` first; only after the
 * stamp is durable does phase 5 swap the public alias. Reverse ordering
 * (swap-then-stamp) opens a window where readers query the new collection but
 * the stamp still describes the old shape.
 *
 * Phase 5 (swap) — Qdrant alias swap (`alias → target_collection`). On a standard
 * install the public name is a collection, not an alias, so the first reindex moves
 * that collection aside: see cli/lib/collections.mjs. Two defensive contracts:
 *   • Resume defensive read (Round-4 Adv-finding): on `--resume` after a
 *     partial reindex (e.g. crash between phase 4 and phase 5),
 *     `runPhase5Swap` first reads the new collection's stamp via
 *     `stamp.read({ collection: targetCollection })` and refuses the swap if
 *     null. Defends against checkpoint-says-phase-4-done-but-it-wasn't
 *     corruption — the checkpoint counter advanced but the underlying write
 *     didn't actually durabilize.
 *   • The old collection is always kept, and the report names it. Removing it
 *     is left to the operator.
 *
 * Phase 6 (verify) — read the active stamp via the alias to confirm the swap
 * landed and the alias-resolved stamp matches the new shape. Optionally compare
 * a sample/count against `expectedCount` (snapshot length) for a coarse
 * sanity check. Returns `{ matches, expected, actual, stamp }` for the report.
 *
 * Phase 7 (report) — print summary stats + the operator-facing restart
 * instruction ("reindex complete; restart the server to load the new
 * collection"), advance `phase_completed: 7`, and either delete the
 * checkpoint state file or rename it to `<path>.archive.json` for
 * post-mortem inspection. The restart instruction is load-bearing: the running
 * server caches its embedder/Memory client at boot; only a process restart
 * picks up the new alias target.
 *
 * Atomic-phase-advance contract (echoed in DE10–DE11): on success, the SAME
 * `checkpoint.write` call persists BOTH the phase outputs AND
 * `phase_completed: N`. Don't write outputs first then bump phase in a separate
 * call — that opens a crash window where the next CLI run sees an incomplete
 * phase but a bumped counter, falsely skipping replay. Phases 4-7 each accept
 * OPTIONAL `state` and `checkpoint` parameters: when both are provided
 * (production CLI orchestration) the atomic write happens; when omitted (unit
 * tests focused on phase mechanics) the phase function still completes its
 * core work but skips the checkpoint write. This mirrors DE10's optional
 * `oldMemory.listFactIds` pattern — keep test ergonomics simple while
 * preserving the production atomicity contract.
 *
 * Public API:
 *   - runPhase1Validate({ ... }) → { proceed, estimate, fromStamp, toShape }
 *   - runPhase2Snapshot({ ... }) → { vault_paths, fact_ids }
 *   - runPhase3Rebuild({ ... })  → { processed, cancelled? }
 *   - runPhase4Stamp({ ... })    → void
 *   - runPhase5Swap({ ... })     → void
 *   - runPhase6Verify({ ... })   → { matches, expected, actual, stamp }
 *   - runPhase7Report({ ... })   → { archivedTo? }
 *   - installSigintHandler({ ... }) → disposer
 */

import fs from 'node:fs/promises';
import path from 'node:path';
import { createHash } from 'node:crypto';
import readline from 'node:readline';
import { parseArgs } from 'node:util';
import { pathToFileURL } from 'node:url';
import { ProviderError } from '../server/lib/provider/errors.mjs';
import { umAdd } from '../server/lib/add.mjs';
import { embed, expectedEmbeddingDim, getEmbedderConfig } from '../server/lib/embed.mjs';
import { readStamp, writeStamp } from '../server/lib/embedding-stamp.mjs';
import { umGetAll, FULL_SCAN_LIMIT } from '../server/lib/mem0-read.mjs';
import { getRealClient } from '../server/lib/qdrant-client-resolver.mjs';
import { requireCheckedKnob, serverUrl } from '../server/lib/checked-knobs.mjs';
import { parseFrontmatter } from '../server/lib/frontmatter.mjs';
import { resolveHistoryDbPath } from '../server/lib/history-db-path.mjs';
import { indexRecord } from '../server/lib/index-record.mjs';
import { createCollections, memoryAt } from './lib/collections.mjs';
import { assertShapeHasDim, runPhase4Stamp, runPhase5Swap, runPhase6Verify } from './lib/swap.mjs';
import { runPhase7Report } from './lib/archive.mjs';

const SCHEMA_VERSION = 1;
// v0.8 G2 — userId resolution for rebuildOne. Mirrors server/mem0-mcp-http.mjs:182
// (env var MEM0_USER_ID, default 'test-user' since cli is not IS_MAIN). Kept local
// rather than promoted to a shared constants module because only one CLI call
// site needs it. Promote if a third call site appears.
const RESOLVED_USER_ID = process.env.MEM0_USER_ID || 'test-user';
const DEFAULT_COLLECTION = 'memories';
// Conservative per-entry token estimate used until snapshot phase (DE10) walks
// real fact bodies. Phase 1's job is to give an order-of-magnitude cost preview
// before the operator consents; the real cost is recomputed in phase 3 against
// actual embedding API token usage.
const ESTIMATE_TOKENS_PER_ENTRY = 200;
// Phase 3 rebuild defaults — kept as named constants so CLI flag wiring (and
// future tuning) has a single source of truth. Tests override via DI to avoid
// real wall-clock waits.
const DEFAULT_MAX_RETRIES = 3;
const DEFAULT_PROGRESS_EVERY = 100;
const DEFAULT_RETRY_BASE_MS = 100;

/**
 * Register a SIGINT (Ctrl-C) handler that aborts the provided AbortController
 * so cancellable phases (currently `runPhase3Rebuild`) stop cleanly between
 * entries. Pair with `runPhase3Rebuild({ abortSignal: controller.signal })`.
 *
 * Behaviour:
 *   - First Ctrl-C → controller.abort() + a one-line notice on `out`. The
 *     in-flight rebuild entry finishes; the next loop iteration observes the
 *     signal, persists progress, and returns `{ cancelled: true }`.
 *   - Second Ctrl-C → if `exitOnSecond` (default), `process.exit(130)` to
 *     force-bail when a phase isn't checking the signal yet (e.g. server-probe
 *     RTT in phase 1). Operators learn the pattern from the first-Ctrl-C
 *     notice.
 *
 * The disposer must be called when the long-running phase is done (success
 * OR error) to keep the SIGINT listener tightly scoped — leaking it across
 * phases would silently absorb default Ctrl-C behaviour after reindex exits.
 *
 * @param {object} params
 * @param {AbortController} params.controller - Controller whose signal phases observe.
 * @param {{ write: (s: string) => void }} [params.out=process.stderr]
 *   Stream for the cancellation notice. Tests pass a buffer.
 * @param {boolean} [params.exitOnSecond=true]
 *   On a SECOND SIGINT, hard-exit with code 130 instead of waiting for graceful
 *   cancel. Tests disable this to assert idempotency.
 * @returns {() => void} Disposer that removes the SIGINT listener.
 */
export function installSigintHandler({ controller, out = process.stderr, exitOnSecond = true } = {}) {
  let firstSeen = false;
  const handler = () => {
    if (firstSeen) {
      if (exitOnSecond) {
        // 128 + SIGINT(2) = 130 — POSIX convention for SIGINT-induced exit.
        // eslint-disable-next-line n/no-process-exit
        process.exit(130);
      }
      return;
    }
    firstSeen = true;
    controller.abort();
    out.write(
      '\n[reindex] cancellation requested; will stop after the current entry, then write a resumable checkpoint. Press Ctrl-C again to force-exit.\n',
    );
  };
  process.on('SIGINT', handler);
  return () => process.off('SIGINT', handler);
}

/**
 * Default interactive prompt — reads a single line from stdin. Replaced in
 * tests via the `prompt` DI parameter so test runs never block.
 *
 * @param {string} question - The prompt text shown to the operator.
 * @returns {Promise<string>} The trimmed line the operator typed (lowercased).
 */
export async function readUserConfirm(question) {
  const rl = readline.createInterface({ input: process.stdin, output: process.stdout });
  try {
    const answer = await new Promise((resolve) => rl.question(question, resolve));
    return String(answer ?? '').trim().toLowerCase();
  } finally {
    rl.close();
  }
}

/**
 * Derive the target Qdrant collection name for one run: the public name,
 * sha8(provider:model) and the run's start time. The time makes every run build
 * a collection of its own, so none is ever rebuilt over one that was in use.
 * Phase 1 records the name on the checkpoint, for --resume.
 *
 * @param {object} params
 * @param {string} params.alias  - The public name (`memories` by default).
 * @param {string} params.provider
 * @param {string} params.model
 * @param {string} params.startedAt - ISO time.
 * @returns {string} `memories_<8 hex chars>_<17 digits>`
 */
function deriveTargetCollection({ alias, provider, model, startedAt }) {
  const hash = createHash('sha256').update(`${provider}:${model}`).digest('hex').slice(0, 8);
  return `${alias}_${hash}_${digitsOf(startedAt)}`;
}

const digitsOf = (isoTime) => isoTime.replace(/\D/g, '');

/**
 * Count `.md` files under the configured vault. Used by phase 1 to estimate
 * how many entries the reindex will process; the snapshot phase (DE10) will
 * replace this with a real listing of fact-bearing entries.
 *
 * Skips silently (returns 0) when the vault dir doesn't exist or isn't
 * configured — phase 1 should still produce an estimate object so the operator
 * sees the cost format even when the vault is empty.
 *
 * @param {string|undefined} vaultDir - Absolute path; typically `env.UM_VAULT_DIR`.
 * @returns {Promise<number>}
 */
async function countVaultMarkdownFiles(vaultDir) {
  if (!vaultDir) return 0;
  try {
    await fs.access(vaultDir);
  } catch {
    return 0;
  }
  let count = 0;
  async function walk(dir) {
    let entries;
    try {
      entries = await fs.readdir(dir, { withFileTypes: true });
    } catch (err) {
      // Fail-soft on unreadable subdirs (EACCES, EPERM, etc.). Phase 1's
      // estimate is intentionally an order-of-magnitude preview; the real
      // count comes from the snapshot phase. A single permission error
      // shouldn't kill the entire validate gate.
      process.stderr.write(`[reindex] could not read ${dir}: ${err.code}; estimate may be low\n`);
      return;
    }
    for (const entry of entries) {
      const abs = path.join(dir, entry.name);
      // Match server/lib/vault.mjs: ignore symlinks defensively, recurse dirs,
      // count regular .md files.
      const lst = await fs.lstat(abs);
      if (lst.isSymbolicLink()) continue;
      if (entry.isDirectory()) {
        await walk(abs);
      } else if (entry.isFile() && entry.name.endsWith('.md')) {
        count += 1;
      }
    }
  }
  await walk(vaultDir);
  return count;
}

/**
 * Refuses unless nothing listens at `url`. Only a refused connection says so: a server that is
 * starting, hangs or answers with an error can still write.
 */
async function requireServerStopped({ fetch, url, timeoutMs = 5000 }) {
  let found;
  try {
    await fetch(`${url}/api/state`, { signal: AbortSignal.timeout(timeoutMs) });
    found = `server is responsive at ${url}`;
  } catch (err) {
    if (err.cause?.code === 'ECONNREFUSED') return;
    found = `cannot tell whether a server runs at ${url} (${err.cause?.message || err.message})`;
  }
  throw new Error(
    `${found}; stop it before reindex, and keep it stopped until the run has finished. ` +
    'If that is not the universal-memory server, add --no-server-probe',
  );
}

/**
 * The vector size the rebuilt collection and its stamp will have: the server's own rule, so the
 * server accepts the stamp at its next boot. A self-hosted model is measured with one probe
 * embed. Refuses when the size cannot be known, before anything is re-embedded.
 *
 * @param {object} params
 * @param {Record<string, string|undefined>} params.env
 * @param {{ embedder: { embed: (text: string) => Promise<number[]> } }} params.memory
 *   Any Memory built from `env`; only its embedder is used.
 * @returns {Promise<number>}
 */
export async function resolveTargetDim({ env, memory }) {
  const provider = env.UM_EMBEDDING_PROVIDER;
  const model = env.UM_EMBEDDING_MODEL;
  const dim = await expectedEmbeddingDim({
    provider,
    model,
    measure: async () => {
      try {
        return (await memory.embedder.embed('_um_dim_probe'))?.length;
      } catch (err) {
        throw new Error(
          `could not measure the vector size of ${provider}/${model}: ${err.message}. ` +
          'Check that the provider is running and that UM_EMBEDDING_MODEL names an embedding model',
          { cause: err },
        );
      }
    },
  });
  if (dim === undefined) {
    throw new Error(
      `cannot tell the vector size of ${provider}/${model}; the server would refuse to start on the result. ` +
      'Check UM_EMBEDDING_MODEL, or add the model to server/lib/pricing.mjs',
    );
  }
  return dim;
}

/**
 * Phase 1 (validate) — see file header for the three gates.
 *
 * @param {object} params
 * @param {{ read: () => Promise<object|null> }} params.stamp
 *   Stamp client; only `read()` is called in phase 1.
 * @param {Record<string, string|undefined>} params.env
 *   Env vars (typically `process.env`). Reads
 *   `UM_EMBEDDING_PROVIDER`/`UM_EMBEDDING_MODEL`/`UM_VAULT_DIR`.
 * @param {{ priceFor: (provider: string, model: string) => { in: number, out: number, type: string, dim?: number } }} params.pricing
 *   Pricing module; `priceFor(provider, model)` shape matches `server/lib/pricing.mjs`.
 * @param {number} [params.toDim]
 *   Vector size of the new model, from `resolveTargetDim`. Omitted → the pricing entry's `dim`.
 * @param {string} [params.alias='memories'] - The public collection name.
 * @param {string} [params.serverProbeUrl] - Where the server would answer; from MEM0_MCP_PORT by default.
 * @param {number} [params.probeTimeoutMs]
 * @param {boolean} params.noServerProbe
 * @param {boolean} params.confirmInteractive
 *   `true` means `--confirm` was passed; the operator pre-approved the run, so
 *   skip the prompt. `false` means run interactively and call `prompt(...)`.
 * @param {Function} [params.fetch=global.fetch]
 *   Probe HTTP client (DI for tests).
 * @param {(question: string) => Promise<string>} [params.prompt=readUserConfirm]
 * @param {{ write: (state: object) => Promise<void> }} params.checkpoint
 *   Checkpoint client; phase 1 calls `write(state)` exactly once on success.
 * @returns {Promise<{ proceed: boolean, estimate: object, fromStamp: object|null, toShape: object }>}
 */
export async function runPhase1Validate({
  stamp,
  env,
  pricing,
  toDim,
  alias = DEFAULT_COLLECTION,
  serverProbeUrl = serverUrl(env),
  probeTimeoutMs,
  noServerProbe,
  confirmInteractive,
  fetch = globalThis.fetch,
  prompt = readUserConfirm,
  checkpoint,
}) {
  // 1. Read current stamp; derive expected shape from env.
  const fromStamp = await stamp.read();
  const toProvider = env.UM_EMBEDDING_PROVIDER;
  const toModel = env.UM_EMBEDDING_MODEL;
  // pricing.priceFor returns { in, out, type, dim? }; dim may be undefined for
  // stub pricing modules used in tests. The no-op gate below compares dim only
  // when present on both sides (skip-null), so missing dim falls back to
  // provider+model equality. Dim is also recorded on the checkpoint for DE11's
  // swap phase.
  const toPrice = pricing.priceFor(toProvider, toModel);
  const toShape = { provider: toProvider, model: toModel, dim: toDim ?? toPrice?.dim };

  // No-op gate: stamp already matches env on (provider, model[, dim]). Refuse —
  // there is nothing to reindex.
  //
  // Dim handling uses skip-null pattern: if EITHER side lacks dim (e.g., test
  // pricing stub omits dim, or stamp predates dim recording), we fall back to
  // provider+model equality. When BOTH sides report dim, we require equality —
  // this catches the OpenAI text-embedding-3-small dim-truncation case (native
  // 1536 vs explicit 512), where provider+model match but the user legitimately
  // wants a reindex into a different-shape collection.
  if (
    fromStamp &&
    fromStamp.provider === toProvider &&
    fromStamp.model === toModel &&
    (toShape.dim == null || fromStamp.dim == null || fromStamp.dim === toShape.dim)
  ) {
    throw new Error(
      `no-op: stamp matches env (${toProvider}/${toModel}); nothing to reindex`,
    );
  }

  // 2. Server gate (skippable via --no-server-probe).
  if (!noServerProbe) await requireServerStopped({ fetch, url: serverProbeUrl, timeoutMs: probeTimeoutMs });

  // 3. Walk vault + count Qdrant entries → estimate.
  // DE9 simplification: we count `.md` files under UM_VAULT_DIR as a proxy for
  // entries. Real fact counts come from the snapshot phase (DE10), which will
  // also count Qdrant entries via a real client. Tests don't assert specific
  // numbers — only types — so 0 from a missing vault is acceptable here.
  const vaultEntries = await countVaultMarkdownFiles(env.UM_VAULT_DIR);
  // DE9: Qdrant count deferred to DE10 snapshot phase (requires a running
  // Qdrant instance and a client — out of scope for the validate gate).
  const qdrantEntries = 0;
  const entries = vaultEntries + qdrantEntries;
  const tokens = entries * ESTIMATE_TOKENS_PER_ENTRY;
  const cost_usd = (tokens / 1000) * (toPrice?.in ?? 0);
  const estimate = { entries, tokens, cost_usd };

  // 4. Print estimate + prompt (interactive mode only). When --confirm was
  // passed (confirmInteractive===true), skip the prompt entirely — the
  // operator pre-approved the run.
  if (!confirmInteractive) {
    process.stdout.write(
      `Reindex estimate: ${entries} entries, ~${tokens} tokens, ~$${cost_usd.toFixed(4)} USD\n` +
      `From: ${fromStamp ? `${fromStamp.provider}/${fromStamp.model}/${fromStamp.dim}` : '(no stamp)'}\n` +
      `To:   ${toShape.provider}/${toShape.model}/${toShape.dim ?? '?'}\n`,
    );
    const answer = await prompt('proceed? [y/N]: ');
    if (String(answer).trim().toLowerCase() !== 'y') {
      throw new Error('reindex cancelled by operator (answered no at confirm prompt)');
    }
  }

  // 5. Atomic-phase-advance: persist phase-1 outputs AND phase_completed=1 in
  // a single write. Crash before this returns → next run sees no checkpoint
  // and replays from phase 1; crash after → next run sees phase_completed=1
  // and skips to phase 2.
  const started_at = new Date().toISOString();
  const target_collection = deriveTargetCollection({
    alias, provider: toShape.provider, model: toShape.model, startedAt: started_at,
  });
  const state = {
    schema_version: SCHEMA_VERSION,
    started_at,
    from: fromStamp,
    to: toShape,
    target_collection,
    phase_completed: 1,
    estimate,
    processed_ids: [],
    last_error: null,
  };
  await checkpoint.write(state);

  return { proceed: true, estimate, fromStamp, toShape };
}

/**
 * Walk a vault directory and return all `.md` file paths (relative to the
 * vault root). Mirrors `countVaultMarkdownFiles` but collects paths instead of
 * counting. Symlinks are skipped to match `server/lib/vault.mjs`. Permission
 * errors on subdirs are reported once to stderr and skipped — phase 2 should
 * not abort on a single unreadable subtree (the operator will see the warning;
 * partial coverage is better than a full halt mid-snapshot).
 *
 * @param {string|undefined} vaultDir - Absolute vault root.
 * @returns {Promise<string[]>}        - Vault-relative `.md` paths.
 */
async function listVaultMarkdownPaths(vaultDir) {
  if (!vaultDir) return [];
  try {
    await fs.access(vaultDir);
  } catch {
    return [];
  }
  const out = [];
  async function walk(dir) {
    let entries;
    try {
      entries = await fs.readdir(dir, { withFileTypes: true });
    } catch (err) {
      process.stderr.write(`[reindex] could not read ${dir}: ${err.code}; some entries may be missing from the snapshot\n`);
      return;
    }
    for (const entry of entries) {
      const abs = path.join(dir, entry.name);
      const lst = await fs.lstat(abs);
      if (lst.isSymbolicLink()) continue;
      if (entry.isDirectory()) {
        await walk(abs);
      } else if (entry.isFile() && entry.name.endsWith('.md')) {
        out.push(path.relative(vaultDir, abs).split(path.sep).join('/'));
      }
    }
  }
  await walk(vaultDir);
  return out;
}

/**
 * Phase 2 (snapshot) — enumerate everything that needs to be rebuilt.
 *
 * Two sources contribute to the snapshot:
 *   1. The vault directory — every `.md` file the server would index (the
 *      shared `indexRecord` rule, #362) is a vault-backed entry whose record
 *      will be re-embedded under the new model in phase 3. The rest (raw
 *      captures, state.md, untitled notes) are counted and printed, not rebuilt.
 *   2. The OLD Qdrant collection — fact-only payloads (entries that have NO
 *      vault file because they were stored as facts via `infer:true`). The
 *      `oldMemory` client is expected to expose a `listFactIds()` method that
 *      returns IDs whose payloads do not correspond to a vault file. DE12's
 *      e2e test exercises this against a real Qdrant; the DI shape here lets
 *      future tests fake it cheaply.
 *
 * Atomic phase-advance: the snapshot AND `phase_completed: 2` are persisted
 * in a single `checkpoint.write` call so a crash between writing the snapshot
 * and bumping the phase counter is impossible.
 *
 * @param {object} params
 * @param {{ dir?: string }} params.vault - Vault config; `dir` is the absolute
 *   path under which to walk for `.md` files.
 * @param {{ listFactIds?: () => Promise<string[]> }} [params.oldMemory]
 *   Optional source for fact-only IDs. Phase 2 tolerates a missing client
 *   (no facts contributed). DE12 wires the real client.
 * @param {object} params.state - Mutable checkpoint state. Phase 2 mutates
 *   `state.snapshot` and `state.phase_completed`.
 * @param {{ write: (s: object) => Promise<void> }} params.checkpoint
 * @param {{ write: (s: string) => void }} [params.out] - where the skip summary goes
 * @returns {Promise<{ vault_paths: string[], fact_ids: string[], skipped: Record<string, number> }>}
 */
export async function runPhase2Snapshot({ vault, oldMemory, state, checkpoint, out = process.stderr }) {
  // #362: only what the server itself indexes (indexRecord, shared with reindexDoc) — not raw
  // captures, state.md or any other frontmatter-less .md.
  const docs = await listIndexableVaultDocs(vault?.dir);
  const vault_paths = docs.paths;
  // Fact-only IDs: prefer an explicit listFactIds() method on the old memory
  // client. Returning [] when the client isn't available keeps the e2e test
  // (DE12) the source of truth for the live-Qdrant path while letting unit
  // tests stub the snapshot directly without a Qdrant. The admitted docs' ids
  // tell it which points are vault-backed (rebuilt from the file instead).
  let fact_ids = [];
  if (oldMemory && typeof oldMemory.listFactIds === 'function') {
    fact_ids = await oldMemory.listFactIds({ vaultIds: docs.ids });
  }
  state.snapshot = { vault_paths, fact_ids };
  state.phase_completed = 2;
  await checkpoint.write(state);
  const reasons = Object.entries(docs.skipped).sort(([a], [b]) => a.localeCompare(b));
  const skippedTotal = reasons.reduce((n, [, c]) => n + c, 0);
  const detail = skippedTotal > 0 ? ` (${reasons.map(([r, c]) => `${r} ${c}`).join(', ')})` : '';
  out.write(`[reindex] phase 2: ${vault_paths.length} vault doc(s) to rebuild; skipped ${skippedTotal} not indexed by the server${detail}\n`);
  return { vault_paths, fact_ids, skipped: docs.skipped };
}

/**
 * The vault docs the server would index (#362): every `.md` whose parsed text passes
 * `indexRecord`, the rule reindexDoc and POST /api/reindex use. Raw captures (no
 * frontmatter), state.md and untitled notes are counted by reason, never rebuilt.
 *
 * @param {string|undefined} vaultDir
 * @returns {Promise<{ paths: string[], ids: string[], skipped: Record<string, number> }>}
 *   `ids`: the admitted docs' frontmatter ids — the metadata.id their points carry.
 */
async function listIndexableVaultDocs(vaultDir) {
  const paths = [];
  const ids = [];
  const skipped = {};
  for (const rel of await listVaultMarkdownPaths(vaultDir)) {
    let rec;
    try {
      rec = indexRecord(parseFrontmatter(await fs.readFile(path.join(vaultDir, rel), 'utf8')));
    } catch {
      rec = { ok: false, reason: 'unreadable' }; // vanished or unreadable mid-walk
    }
    if (rec.ok) {
      paths.push(rel);
      ids.push(rec.id);
    } else {
      skipped[rec.reason] = (skipped[rec.reason] ?? 0) + 1;
    }
  }
  return { paths, ids, skipped };
}

/**
 * Sleep for `ms` milliseconds. Lifted to a named function so tests that want
 * to override timing (none in DE10 — the tests stub on attempt count, not
 * wall-clock) have a single seam.
 */
function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

/**
 * Write one fact-only entry into the new collection: the same point, with a new vector. The
 * id and payload stay as they are, because other points refer to the id (supersededBy) and the
 * payload is the only record of when and from where the fact came. It does not go through umAdd,
 * which would give it a new id and date and refuses a payload that has the server's own fields
 * (surfaces, dedupCount, ...), as every stored fact does.
 */
async function rebuildFact(newMemory, vault, id, { _qdrantClient, _embedProviderOverride }) {
  const { payload } = await vault.readFact(id);
  if (!payload.data) return { ok: false, reason: 'no_text' };
  const { vector } = await embed(payload.data, { _providerOverride: _embedProviderOverride });
  const client = _qdrantClient ?? await getRealClient(newMemory);
  await client.upsert(newMemory.config.vectorStore.config.collectionName, { points: [{ id, vector, payload }] });
  return undefined;
}

/**
 * Re-embed a single entry into the new collection: a vault doc (`*.md`) from its file through
 * umAdd, anything else as a fact (rebuildFact). Resolves to `{ ok: false, reason }` for an entry
 * that is not written.
 */
async function rebuildOne(newMemory, vault, id, { _qdrantClient, _embedProviderOverride } = {}) {
  if (!id.endsWith('.md')) return rebuildFact(newMemory, vault, id, { _qdrantClient, _embedProviderOverride });
  const parsed = await vault.read(id);
  const { frontmatter } = parsed;
  // #362: a vault doc is rebuilt as reindexDoc writes it (title + body, schema_version
  // metadata). A path the rule refuses — only possible when resuming a snapshot taken
  // before #362 — is reported to the caller and never written.
  const rec = indexRecord(parsed);
  if (!rec.ok) return rec;
  const { text, metadata } = rec;
  await umAdd({
    memory: newMemory,
    text,
    // forward-compat: no current writer emits userId in vault frontmatter
    // (canonical schema in docs/frontmatter-schema.md does not define it),
    // so RESOLVED_USER_ID is the always-fires path in production.
    userId: frontmatter.userId ?? RESOLVED_USER_ID,
    metadata,
    infer: false,
    // D1 R14: reindex Phase 3 must bypass dedup. Without _systemMigration:true,
    // a rebuild would inadvertently merge the rebuilt doc into a different
    // doc's record under the same userId (uuidv5 hash collision). Trusted
    // server-internal seam (NOT in metadata — see G11 trust boundary in spec
    // §4.5.1; metadata.systemMigration is REJECTED at umAdd entry).
    _systemMigration: true,
    _qdrantClient,
    _embedProviderOverride,
  });
  return undefined;
}

/**
 * Phase 3 (rebuild) — write every snapshot entry into the new collection.
 *
 * Resume contract: entries already in `state.processed_ids` are filtered out
 * before the loop runs. After a successful add, `state.processed_ids.push(id)`
 * runs synchronously so the in-memory state matches what we will persist at
 * the next checkpoint write.
 *
 * Retry contract (Adv-4): on `PROVIDER_RATELIMIT`-class errors we retry with
 * exponential backoff (`baseMs * 2^attempt`) up to `maxRetries`. On exhaustion
 * we write the checkpoint (so the operator's next `--resume` skips everything
 * we already processed) and throw a fresh `ProviderError` whose message
 * includes `--resume` so the CLI surface layer can print actionable guidance.
 * Non-rate-limit errors (e.g., `PROVIDER_UPSTREAM`, network blips) propagate
 * immediately — phase 3 doesn't second-guess the operator on configuration or
 * data-shape failures — but we still best-effort-persist progress made BEFORE
 * the failed entry so a `--resume` after the operator addresses the root cause
 * picks up from the last completed entry rather than replaying the whole phase.
 *
 * Atomic phase-advance contract: the FINAL entry's `processed_ids.push` AND
 * `phase_completed = 3` are bundled into a single terminal
 * `checkpoint.write(state)` call. Any per-entry progress writes triggered by
 * `progressEvery` happen BEFORE this terminal write — they NEVER set
 * `phase_completed = 3`. This avoids the crash window where phase 3's last
 * entry succeeds but the next CLI run sees `phase_completed = 2` and replays
 * the entire phase from scratch (idempotent, but expensive on a 10k-entry vault).
 *
 * @param {object} params
 * @param {object} params.newMemory - Where to write; `memoryAt(...)` is enough.
 * @param {{ snapshot: { vault_paths: string[], fact_ids: string[] }, processed_ids: string[] }} params.state
 *   Mutable. Phase 3 pushes to `processed_ids`, counts entries it did not write in `skipped`
 *   and sets `phase_completed`.
 * @param {{ write: (s: object) => Promise<void> }} params.checkpoint
 * @param {{ read: (path: string) => Promise<{ frontmatter: object, body: string }>, readFact: (id: string) => Promise<{ id: string, payload: object }> }} params.vault
 * @param {number} [params.maxRetries=3]    - Per-entry retry budget on PROVIDER_RATELIMIT.
 * @param {number} [params.progressEvery=100] - Write a progress checkpoint every N entries.
 * @param {number} [params.retryBaseMs=100] - Base delay for exponential backoff. Tests pass 0.
 * @param {AbortSignal} [params.abortSignal] - Optional cancellation signal. When
 *   aborted, the rebuild loop persists progress + returns `{ cancelled: true }`
 *   without bumping `phase_completed`. Pair with `installSigintHandler` to wire
 *   a Ctrl-C handler in CLI driver scripts.
 * @returns {Promise<{ processed: number, cancelled?: boolean }>}
 */
export async function runPhase3Rebuild({
  newMemory,
  state,
  checkpoint,
  vault,
  maxRetries = DEFAULT_MAX_RETRIES,
  progressEvery = DEFAULT_PROGRESS_EVERY,
  retryBaseMs = DEFAULT_RETRY_BASE_MS,
  abortSignal,
  out = process.stderr,
  _qdrantClient,
  _embedProviderOverride,
}) {
  const snapshot = state.snapshot || { vault_paths: [], fact_ids: [] };
  let skipped = 0;
  // Iterate vault entries first, then fact-only IDs. Order is incidental for
  // correctness (each add is independent), but stable for log readability.
  const allIds = [...(snapshot.vault_paths || []), ...(snapshot.fact_ids || [])];
  // Resume: skip anything already processed. Use Set for O(1) membership.
  const done = new Set(state.processed_ids || []);
  const todo = allIds.filter((id) => !done.has(id));

  // processed_ids may be a Set on a resumed state (the checkpoint client
  // upgrades it on first addProcessedId call). Re-canonicalize to Array here
  // so the final write surfaces the shape the tests assert and the JSON
  // serializer round-trips cleanly. addProcessedId is intentionally NOT used
  // — its Set upgrade trips assert.deepEqual against an Array.
  if (!Array.isArray(state.processed_ids)) {
    state.processed_ids = [...(state.processed_ids ?? [])];
  }

  let processedThisRun = 0;
  for (let i = 0; i < todo.length; i++) {
    // Graceful-cancel check (SIGINT via installSigintHandler, or any caller-
    // provided AbortSignal). Stops between entries so the in-flight rebuildOne
    // is never interrupted mid-write. Persist whatever was completed before
    // bailing — phase_completed stays unset so a subsequent --resume picks up
    // here; processed_ids carries the durability of completed entries.
    if (abortSignal?.aborted) {
      try { await checkpoint.write(state); } catch (_e) { /* best-effort */ }
      return { processed: processedThisRun, cancelled: true };
    }
    const id = todo[i];
    const isLast = i === todo.length - 1;

    // Per-entry retry loop. Exponential backoff on PROVIDER_RATELIMIT only;
    // every other error class propagates immediately.
    let attempt = 0;
    // eslint-disable-next-line no-constant-condition
    while (true) {
      try {
        const refused = await rebuildOne(newMemory, vault, id, { _qdrantClient, _embedProviderOverride });
        if (refused?.ok === false) {
          // Marked processed below, so a resume does not retry it.
          skipped += 1;
          state.skipped = (state.skipped ?? 0) + 1;
          out.write(`[reindex] phase 3: skipped ${id}: ${refused.reason} (not indexed by the server)\n`);
        }
        break;
      } catch (err) {
        const isRateLimit = err instanceof ProviderError && err.class === 'PROVIDER_RATELIMIT';
        if (!isRateLimit) {
          // Persist progress made before this entry so --resume can pick up
          // after a transient upstream error (PROVIDER_UPSTREAM, network blip,
          // etc.). Best-effort: a checkpoint write failure must not mask the
          // original error the operator needs to see.
          try { await checkpoint.write(state); } catch (_e) { /* best-effort */ }
          throw err;
        }
        if (attempt >= maxRetries) {
          // Exhausted the budget. Persist whatever we managed to complete so
          // the next --resume picks up exactly where we left off, then throw
          // a fresh PROVIDER_RATELIMIT with --resume guidance baked in.
          try { await checkpoint.write(state); } catch (_e) { /* best-effort */ }
          throw new ProviderError({
            class: 'PROVIDER_RATELIMIT',
            provider: err.provider,
            status: err.status,
            message: `phase-3 rate-limit retries exhausted (${maxRetries} attempts) on entry "${id}": ${err.message}; pass --resume to continue from the last completed entry once the provider quota recovers, and keep the server stopped until then`,
            retryable: true,
            cause: err,
          });
        }
        const delay = retryBaseMs > 0 ? retryBaseMs * Math.pow(2, attempt) : 0;
        if (delay > 0) await sleep(delay);
        attempt += 1;
      }
    }

    state.processed_ids.push(id);
    processedThisRun += 1;

    if (isLast) {
      // Terminal atomic write — Adv-4 contract: phase_completed AND the final
      // processed_id MUST land in the same writeCheckpoint call.
      state.phase_completed = 3;
      await checkpoint.write(state);
    } else if (processedThisRun % progressEvery === 0) {
      // Progress checkpoint — phase_completed deliberately NOT bumped here.
      await checkpoint.write(state);
    }
  }

  // Edge case: snapshot was empty or fully covered by processed_ids on resume.
  // Still need to advance phase_completed = 3 so phase 4 can run; do it in one
  // write to honour the atomic contract.
  if (todo.length === 0 && state.phase_completed !== 3) {
    state.phase_completed = 3;
    await checkpoint.write(state);
  }

  return { processed: processedThisRun, skipped };
}

// Phases 4-7 — extracted into cli/lib/swap.mjs (phases 4, 5, 6) and
// cli/lib/archive.mjs (phase 7) in v0.8 to bring this file under the
// 1500-line threshold per the v0.8 ROADMAP item. Functions are imported
// at the top of this file and re-exported here so existing test imports
// (`import { runPhase4Stamp } from '../reindex.mjs'`) keep working.
export { runPhase4Stamp, runPhase5Swap, runPhase6Verify, runPhase7Report };

// ────────────────────────────────────────────────────────────────────────
// CLI orchestrator (v0.8 — closes the "no end-to-end driver" gap that
// blocked DE12). Public functions:
//   - createMemoryInstance({env, collection})   — build a Memory bound to a
//     specific qdrant collection, for cli/mem0-import.mjs. A reindex itself
//     never opens one (see cli/lib/collections.mjs).
//   - createVaultAdapter({vaultDir, oldMemory, userId}) — { dir, read(path),
//     readFact(id) } adapter consumed by phase 3: a vault doc from disk, a
//     fact-only point via the native umGetAll enumeration (#231 — mem0 3.x
//     getAll cannot scope UM's payloads).
//   - wrapOldMemoryForReindex(memory, {userId}) — adds a
//     listFactIds({vaultIds}) method to a Memory instance (the snapshot-time
//     set diff against the admitted vault docs' ids). Phase 2's contract.
//   - runReindex(opts) — sequences phases 1→7, handles --resume + SIGINT.
//   - main(argv) — argv parsing + adapter construction + exit-code mapping.
// ────────────────────────────────────────────────────────────────────────

/**
 * Build a Memory instance configured from env + an explicit collection name.
 * Mirrors `initMemory()` in `server/mem0-mcp-http.mjs`.
 *
 * @param {object} params
 * @param {object} params.env         - Process env (UM_EMBEDDING_PROVIDER, etc.).
 * @param {string} params.collection  - Qdrant collection name.
 * @returns {Promise<object>}         - Live mem0ai Memory instance.
 */
export async function createMemoryInstance({ env, collection }) {
  const { Memory } = await import('../server/lib/mem0.mjs');
  const { getFactsLlmConfig } = await import('../server/lib/facts.mjs');
  return new Memory({
    version: 'v1.1',
    embedder: getEmbedderConfig(env),
    vectorStore: {
      provider: 'qdrant',
      config: {
        host: env.QDRANT_HOST || 'localhost',
        // As the server reads it: a malformed QDRANT_PORT throws rather than meaning 6333.
        port: requireCheckedKnob('QDRANT_PORT', env),
        collectionName: collection,
      },
    },
    llm: getFactsLlmConfig(env),
    historyDbPath: resolveHistoryDbPath(env).path, // the server's own rule (/var/lib/mem0 mount, else /tmp)
  });
}

/**
 * Vault adapter exposing { dir, read(path), readFact(id) }.
 *
 *   - `read`: a `*.md` file under `vaultDir`, in `parseFrontmatter()` shape.
 *   - `readFact`: a fact-only point, `{ id, payload }` as Qdrant holds it. Looked
 *     up via the native enumeration (`umGetAll`, #231 — mem0 3.x getAll cannot
 *     scope UM's camelCase payloads), whose projection is undone here.
 *
 * readFact caches the enumeration on first miss so repeated
 * lookups don't re-pull the entire collection. `_listAll` is the DI seam
 * (round-2 #231 review — both snapshot enumerations were seam-less and
 * therefore untestable without a live qdrant).
 */
export async function createVaultAdapter({ vaultDir, oldMemory, userId, _listAll = umGetAll }) {
  let factCache = null;
  async function loadFactCache() {
    if (factCache != null) return factCache;
    // #231: native enumeration (mem0 3.x getAll rejects camelCase entity
    // params and can never scope UM's payloads). FULL_SCAN_LIMIT: the old
    // bare getAll silently capped at mem0's default 100 — a latent U2-class
    // truncation for any corpus past 100 facts on this SNAPSHOT path.
    const all = await _listAll(oldMemory, { userId, limit: FULL_SCAN_LIMIT });
    const rows = all?.results || all || [];
    // A saturated scan on a SNAPSHOT path is data loss, not a page — fail
    // loud (round-2 #231 review; reindex needs paging past this scale).
    if (rows.length >= FULL_SCAN_LIMIT) {
      throw new Error(`reindex fact-cache scan saturated at FULL_SCAN_LIMIT=${FULL_SCAN_LIMIT} — refusing a truncated snapshot`);
    }
    const byId = new Map();
    for (const item of rows) {
      if (item?.id) byId.set(item.id, item);
    }
    factCache = byId;
    return factCache;
  }
  return {
    dir: vaultDir,
    async read(relPath) {
      return parseFrontmatter(await fs.readFile(path.join(vaultDir, relPath), 'utf8'));
    },
    async readFact(id) {
      const item = (await loadFactCache()).get(id);
      if (!item) {
        throw new Error(`vault.readFact: fact-only ID not found in oldMemory: ${id}`);
      }
      // umGetAll splits a payload into the text, the metadata and a few named fields.
      const { id: _id, memory, metadata, ...fields } = item;
      return { id, payload: { ...metadata, ...fields, data: memory } };
    },
  };
}

/**
 * Wrap a Memory instance with `listFactIds({ vaultIds })`. Returns the IDs in
 * the old collection that do NOT correspond to a vault doc phase 2 rebuilds
 * from its file — those are the fact-only entries that phase 2 must add to the
 * snapshot. A point is vault-backed when its metadata.id is one of `vaultIds`:
 * the admitted docs' frontmatter ids, which is what reindexDoc stores (#362 —
 * matching on vault paths never hit a real point, so every doc was rebuilt twice).
 *
 * Implemented as a Proxy so all other Memory methods pass through unchanged.
 */
export function wrapOldMemoryForReindex(memory, { userId, _listAll = umGetAll }) {
  return new Proxy(memory, {
    get(target, prop, receiver) {
      if (prop === 'listFactIds') {
        return async ({ vaultIds = [] } = {}) => {
          const vaultIdSet = new Set(vaultIds);
          // #231: same native enumeration + full-scan limit + loud
          // saturation as loadFactCache above (the two must see the SAME
          // point set).
          const all = await _listAll(target, { userId, limit: FULL_SCAN_LIMIT });
          const rows = all?.results || all || [];
          if (rows.length >= FULL_SCAN_LIMIT) {
            throw new Error(`reindex listFactIds scan saturated at FULL_SCAN_LIMIT=${FULL_SCAN_LIMIT} — refusing a truncated snapshot`);
          }
          const out = [];
          for (const item of rows) {
            const id = item?.id;
            if (!id) continue;
            if (vaultIdSet.has(item?.metadata?.id)) continue;
            out.push(id);
          }
          return out;
        };
      }
      return Reflect.get(target, prop, receiver);
    },
  });
}

/**
 * Top-level reindex orchestrator. Sequences phases 1→7, handles `--resume`,
 * wires the SIGINT handler around phase 3. Constructs all adapters from
 * env/opts.
 *
 * Resume contract (per spec §6.3): each phase's atomic-advance writes
 * `phase_completed=N` and any phase outputs in a single checkpoint write.
 * On `--resume`, we read the checkpoint and skip every phase whose
 * `phase_completed` covers it. Phases 1 and 7 are idempotent and may
 * re-run; phases 2-6 are gated.
 *
 * @param {object} opts
 * @param {object} [opts.env]              - process.env-shaped object.
 * @param {string} opts.vaultDir           - Absolute UM_VAULT_DIR path.
 * @param {string} opts.checkpointPath     - Resume checkpoint file path.
 * @param {boolean} [opts.confirm]         - Skip phase 1 interactive prompt.
 * @param {boolean} [opts.resume]          - Read existing checkpoint.
 * @param {boolean} [opts.noServerProbe]   - Skip optional UM server up-check.
 * @param {boolean} [opts.dryRun]          - Run phase 1 only.
 * @param {object}  [opts.io]              - { stdout, stderr } streams.
 * @returns {Promise<{exitCode:number, message?:string}>}
 */
export async function runReindex(opts) {
  const {
    env = process.env,
    vaultDir,
    checkpointPath,
    confirm = false,
    resume = false,
    noServerProbe = false,
    dryRun = false,
    io = { stdout: process.stdout, stderr: process.stderr },
  } = opts;

  if (!vaultDir) throw new Error('runReindex: vaultDir is required (set UM_VAULT_DIR)');
  if (!checkpointPath) throw new Error('runReindex: checkpointPath is required');

  const userId = env.MEM0_USER_ID || RESOLVED_USER_ID;
  const alias = env.QDRANT_COLLECTION || DEFAULT_COLLECTION;
  // As the server reads it: a malformed QDRANT_PORT throws rather than meaning 6333.
  const server = { host: env.QDRANT_HOST || 'localhost', port: requireCheckedKnob('QDRANT_PORT', env) };

  const { createCheckpointClient } = await import('./lib/checkpoint.mjs');
  const pricing = await import('../server/lib/pricing.mjs');

  const checkpoint = createCheckpointClient(checkpointPath);
  let state = null;
  io.stderr.write(
    `[reindex] ${noServerProbe ? 'not looking for a running server' : `looking for a running server at ${serverUrl(env)} only`}. ` +
    'Stop the server, wherever it runs, and keep it stopped until this run has finished. A memory it saves meanwhile stops ' +
    'the run with nothing lost; one it saves in the last moments can be lost\n',
  );
  const serverStopped = async () => {
    if (!noServerProbe) await requireServerStopped({ fetch: globalThis.fetch, url: serverUrl(env) });
  };

  if (resume) {
    state = await checkpoint.read();
    if (!state) {
      io.stderr.write('[reindex] --resume passed but no checkpoint found; nothing to resume\n');
      return { exitCode: 1, message: 'no checkpoint to resume from' };
    }
    assertShapeHasDim(state.to); // now, not at phase 4: everything is re-embedded in between
    io.stdout.write(`[reindex] resuming from checkpoint (phase_completed=${state.phase_completed})\n`);
    if (state.phase_completed < 5) await serverStopped();
    const { to } = state;
    if (to.provider !== env.UM_EMBEDDING_PROVIDER || to.model !== env.UM_EMBEDDING_MODEL) {
      throw new Error(
        `the checkpoint is for ${to.provider}/${to.model}, but the environment names ` +
        `${env.UM_EMBEDDING_PROVIDER}/${env.UM_EMBEDDING_MODEL}; set it back, or run without --resume to start over`,
      );
    }
    if (state.phase_completed >= 2 && state.phase_completed < 5 && !state.fingerprint) {
      throw new Error('the checkpoint is from a version that could not finish a reindex; run again without --resume to start over');
    }
  }

  // oldMemory is the public name: the collection in use now, whatever it is called.
  const oldMemory = memoryAt(server, alias);
  const qdrant = createCollections(await getRealClient(oldMemory), io.stderr);
  const stamp = {
    read: ({ collection }) => readStamp({ memory: memoryAt(server, collection) }),
    write: writeStamp,
  };

  if ((state?.phase_completed ?? 0) < 3) {
    await qdrant.refuseInterrupted(alias);
    if ((await qdrant.resolve(alias)).kind === 'missing') {
      throw new Error(`${alias} does not exist in the Qdrant at ${server.host}:${server.port}, so there is nothing to reindex`);
    }
  }

  // Phase 1 — validate. Persists `state` (incl. target_collection) to the
  // checkpoint. Skipped on resume.
  if (!state || state.phase_completed < 1) {
    // Every entry is read and written under this id, and the server reads only its own.
    const entries = await qdrant.count(alias);
    const owned = await qdrant.count(alias, { userId });
    if (owned === 0 && entries > 0) {
      throw new Error(
        `none of the ${entries} entries in ${alias} belong to MEM0_USER_ID=${userId}; set MEM0_USER_ID to the value the server runs with`,
      );
    }
    if (owned < entries) {
      io.stderr.write(`[reindex] ${entries - owned} entries belong to another user id; they are not rebuilt and stay in the old collection\n`);
    }
    const { UM_EMBEDDING_PROVIDER: provider, UM_EMBEDDING_MODEL: model } = env;
    const result = await runPhase1Validate({
      stamp: { read: () => stamp.read({ collection: alias }) },
      env,
      pricing,
      toDim: await resolveTargetDim({
        env,
        memory: { embedder: { embed: async (text) => (await embed(text, { provider, model })).vector } },
      }),
      alias,
      noServerProbe,
      // confirmInteractive=true means "operator pre-approved via --confirm,
      // skip the prompt" (per phase 1's JSDoc at line 305-307). Pass the
      // flag through unchanged — earlier inversion was a B1-class bug
      // caught in PR #45 review.
      confirmInteractive: !!confirm,
      checkpoint,
    });
    if (!result.proceed) {
      return { exitCode: 0, message: 'no-op (already on target shape)' };
    }
    state = await checkpoint.read();
  }

  if (dryRun) {
    return { exitCode: 0, message: 'dry-run complete (phase 1 only)' };
  }

  const vault = await createVaultAdapter({ vaultDir, oldMemory, userId });

  if (state.phase_completed < 3) {
    if (state.processed_ids?.length) {
      // Before spending anything on the rest: the server may have run since the first part.
      await qdrant.requireUnchanged(alias, state.fingerprint);
    } else {
      // Phase 2 — snapshot. Walks vault + lists fact-only IDs from oldMemory. Repeated on a
      // resume while nothing is recorded as rebuilt, in a new collection: the run that stopped
      // may have written entries to its own and not got to recording them.
      if (resume) {
        state.started_at = new Date().toISOString();
        state.target_collection = deriveTargetCollection({ alias, ...state.to, startedAt: state.started_at });
      }
      await qdrant.createTarget({ alias, target: state.target_collection, size: state.to.dim });
      state.fingerprint = await qdrant.fingerprint(alias);
      await runPhase2Snapshot({
        vault: { dir: vaultDir },
        oldMemory: wrapOldMemoryForReindex(oldMemory, { userId }),
        out: io.stderr,
        state,
        checkpoint,
      });
      // Again, now that the entries are read: another reindex can have moved them in between.
      await qdrant.refuseInterrupted(alias);
    }
  }

  const newMemory = memoryAt(server, state.target_collection);

  // Phase 3 — rebuild. SIGINT handler installed for graceful cancel.
  if (state.phase_completed < 3) {
    const controller = new AbortController();
    const dispose = installSigintHandler({ controller, out: io.stderr });
    try {
      const result = await runPhase3Rebuild({
        newMemory,
        state,
        checkpoint,
        vault,
        abortSignal: controller.signal,
        out: io.stderr,
      });
      if (result?.cancelled) {
        const processed = state.processed_ids?.length ?? 0;
        io.stderr.write(
          `[reindex] cancelled by SIGINT after ${processed} entries — keep the server stopped and rerun with --resume to continue\n`,
        );
        return { exitCode: 0, message: 'cancelled by SIGINT' };
      }
    } finally {
      dispose();
    }
  }

  // Phase 4 — write the new collection's stamp.
  if (state.phase_completed < 4) {
    await runPhase4Stamp({
      memory: newMemory,
      stamp,
      targetCollection: state.target_collection,
      newStampShape: state.to,
      state,
      checkpoint,
    });
  }

  // Phase 5 can delete the original. A server that was started since would write to it.
  if (state.phase_completed < 5) await serverStopped();

  const expectedCount =
    (state.snapshot?.vault_paths?.length || 0) +
    (state.snapshot?.fact_ids?.length || 0) -
    (state.skipped ?? 0);

  // Phase 5 — alias swap, once the target's stamp and entry count are right.
  let moved = false;
  if (state.phase_completed < 5) {
    // mem0 opens `<name>_entities` on every delete and creates it when missing. UM puts nothing
    // in it, and left at the old vector size it makes each delete log an error.
    await qdrant.deleteIfEmpty(`${alias}_entities`);
    moved = await runPhase5Swap({
      qdrant,
      alias,
      targetCollection: state.target_collection,
      stamp,
      expectedCount,
      // From the run's start time, so a resumed run continues the same copy.
      savedAs: `${alias}_before_reindex_${digitsOf(state.started_at)}`,
      fingerprint: state.fingerprint,
      state,
      checkpoint,
    });
  }

  // Phase 6 — verify alias resolves to a stamped + correctly-sized collection.
  if (state.phase_completed < 6) {
    const result = await runPhase6Verify({
      stamp,
      qdrant,
      alias,
      newStampShape: state.to,
      // Not when an earlier run moved the alias: a server may have stored more since.
      expectedCount: moved ? expectedCount : undefined,
      state,
      checkpoint,
    });
    if (!result.matches) {
      io.stderr.write(
        `[reindex] WARNING phase 6 verify mismatch: expected=${result.expected} actual=${result.actual}\n`,
      );
    }
  }

  // Phase 7 — report (idempotent).
  await runPhase7Report({
    state,
    checkpoint,
    statePath: checkpointPath,
    io,
  });

  return { exitCode: 0 };
}

/** `text` with every provider API key blanked out: a provider or a proxy can repeat it in an error. */
function withoutKeys(text, env) {
  const keys = Object.entries(env).filter(([name, value]) => name.endsWith('_API_KEY') && value).map(([, value]) => value);
  return keys.reduce((t, key) => t.replaceAll(key, '[API key]'), text);
}

/**
 * CLI entry. Parses argv via node:util parseArgs; calls runReindex; maps
 * outcome to an exit code. Importable as a function for testing.
 */
export async function main(argv = process.argv) {
  let parsed;
  try {
    parsed = parseArgs({
      args: argv.slice(2),
      options: {
        confirm: { type: 'boolean' },
        resume: { type: 'boolean' },
        'no-server-probe': { type: 'boolean' },
        'keep-old': { type: 'boolean' },
        'checkpoint-path': { type: 'string' },
        'dry-run': { type: 'boolean' },
        help: { type: 'boolean', short: 'h' },
      },
      allowPositionals: false,
    });
  } catch (err) {
    process.stderr.write(`error: ${err.message}\nrun with --help for usage\n`);
    return 2;
  }
  const values = parsed.values;

  if (values.help) {
    process.stdout.write(
      `um reindex — re-embed all entries under a new provider/model.

Usage: node cli/reindex.mjs [--confirm] [--resume] [--no-server-probe]
                            [--keep-old] [--dry-run] [--checkpoint-path PATH]

Run it from a checkout with the server stopped, after \`npm ci\` in server/.
The server's own settings are the right environment:
  node --env-file=server/.env cli/reindex.mjs --confirm

Required env: UM_EMBEDDING_PROVIDER, UM_EMBEDDING_MODEL (the new ones),
              UM_VAULT_DIR, the provider's API key if it needs one.
Optional env: MEM0_USER_ID (default 'test-user'; must be the server's),
              QDRANT_HOST (localhost), QDRANT_PORT (6333),
              QDRANT_COLLECTION (default 'memories'),
              MEM0_MCP_PORT (6335; where to look for a running server).

Flags:
  --confirm             skip the phase-1 estimate prompt
  --resume              read checkpoint; skip already-completed phases
  --no-server-probe     do not check that the server is stopped. The check looks on
                        this machine only, at the port in MEM0_MCP_PORT. A memory
                        saved during a run stops it, and one saved at the very end
                        can be lost
  --keep-old            accepted, changes nothing: the old collection is always
                        kept, and the report names it
  --dry-run             run phase 1 only (validate + estimate)
  --checkpoint-path     state file path (default: ./reindex.checkpoint.json)
  --help, -h            print this message

Exit codes:
  0  reindex complete (or cancelled cleanly via SIGINT)
  1  validation failure or unrecoverable error
  2  argv parse error
`,
    );
    return 0;
  }

  const env = process.env;
  if (!env.UM_VAULT_DIR) {
    process.stderr.write('error: UM_VAULT_DIR not set\n');
    return 1;
  }
  if (!env.UM_EMBEDDING_PROVIDER || !env.UM_EMBEDDING_MODEL) {
    process.stderr.write(
      'error: UM_EMBEDDING_PROVIDER and UM_EMBEDDING_MODEL must be set\n',
    );
    return 1;
  }

  const checkpointPath =
    values['checkpoint-path'] ||
    path.join(process.cwd(), 'reindex.checkpoint.json');

  try {
    const result = await runReindex({
      env,
      vaultDir: env.UM_VAULT_DIR,
      checkpointPath,
      confirm: !!values.confirm,
      resume: !!values.resume,
      noServerProbe: !!values['no-server-probe'],
      dryRun: !!values['dry-run'],
    });
    process.stdout.write(
      result.message ? `[reindex] ${result.message}\n` : '[reindex] reindex complete\n',
    );
    return result.exitCode;
  } catch (err) {
    process.stderr.write(withoutKeys(`[reindex] FATAL: ${err.message}\n`, env));
    if (err instanceof ProviderError && err.message && /resume/i.test(err.message)) {
      // ProviderError already includes the resume hint in its message.
    } else if (err.stack) {
      process.stderr.write(withoutKeys(err.stack + '\n', env));
    }
    return 1;
  }
}

// CLI guard — only run main() when invoked directly (`node cli/reindex.mjs`).
// Importing this module in tests does not trigger main(). Robust against
// process.argv[1] being undefined (e.g. node -e "...").
const _calledDirectly =
  typeof process.argv[1] === 'string' &&
  import.meta.url === pathToFileURL(process.argv[1]).href;
if (_calledDirectly) {
  main().then(
    (code) => process.exit(code),
    (err) => {
      process.stderr.write(`[reindex] uncaught: ${err?.stack || err}\n`);
      process.exit(1);
    },
  );
}
