/**
 * server/lib/add.mjs — umAdd() orchestrator: replaces mem0.add() in production.
 *
 * Pipeline (spec §4.3):
 *   1. infer:true  → facts(text)  → string[]; one embed() per fact; one qdrant upsert per fact.
 *   2. infer:false → embed(text)  → one vector; one qdrant upsert.
 *   3. Each call goes through embed/facts orchestrators which emit
 *      um_provider_* metrics with surface=embed / surface=facts.
 *
 * D1 cross-surface dedup hook (2026-05-09 spec §4 + plan D.1/D.2/D.3):
 *   - Reserved-field guard: assertNoReservedFields runs at entry, OUTSIDE
 *     withRequestContext, so caller-input errors don't acquire a request-id
 *     child logger context.
 *   - Eligibility: dedup runs UNLESS UM_DEDUP_ENABLED='false' (default ON
 *     since v1.1 flag-flip; opt-out only) AND not a system doc AND
 *     _systemMigration !== true. Independent of `infer` per DP6/DP7 —
 *     vault docs (infer:false) CAN duplicate cross-surface and SHOULD merge.
 *   - Per dedup-eligible item: Layer 1 (hash) → Layer 2 (embedding); on hit,
 *     mergeSurface and emit DEDUP_MERGED event instead of upsert.
 *   - Gap-5 P3 (ADR-0007 Option C): a Layer-2 embedding hit that is
 *     supersede-eligible (autosupersede on + partitioned) AND in the
 *     contradiction-overlap band is judged inline; a confirmed contradiction
 *     DEFERS the keep-older merge — the newer fact is upserted as its own
 *     status:current point and the older point is demoted afterwards
 *     (SUPERSEDED_INBAND). Hash hits are exact text → never judged.
 *   - Fail-soft on dedup query error: log+metric, fall through to plain upsert.
 *   - Point-ID: dedup-eligible writes use uuidv5(`${itemHash}:${userId}${suffix}`,
 *     NAMESPACE_UM) for TOCTOU-resistant deterministic IDs. Suffix is empty when
 *     both lane and persona are unset (D2 back-compat — reduces to the legacy
 *     `${hash}:${userId}` shape so pre-D2 dedup-eligible IDs are preserved);
 *     else `:${lane||''}:${persona||''}` so per-(lane, persona) partitions
 *     collide on writes independently. Non-dedup writes use randomUUID().
 *
 * Return shape mirrors mem0's add():
 *   { results: [{ id, memory, event: 'ADD' | 'DEDUP_MERGED' | 'SUPERSEDED_INBAND' | 'IDENTITY_UPSERT' }, ...] }
 *   SUPERSEDED_INBAND (Gap-5 P3) additionally carries `supersededId` (the demoted older point).
 *   IDENTITY_UPSERT (#279) is the identity-addressed ADR full-replace path — see performIdentityUpsert.
 *
 * Qdrant payload schema (LOAD-BEARING — see spec §4.3, §9 risk row 1):
 *   - camelCase userId, createdAt
 *   - metadata fields FLATTENED to top level (no sub-object)
 *   - getAll/search via mem0 must continue to find these writes
 *   - D1 additions: surfaces[], projects[], dedupCount, dedupVersion, dedupLastSeenAt
 *
 * The Qdrant client is injected via `_qdrantClient` (test seam) or
 * constructed at call time from the memory's host/port config. cli/reindex.mjs
 * (docPoint) uses that seam and `_embedProviderOverride` in production too, to take
 * the payload of a vault doc without the write: it stops unless a
 * `_systemMigration` call writes exactly one point.
 *
 * Errors propagate raw to the caller. Production callers (server/mem0-mcp-http.mjs)
 * wrap umAdd() in withRetry({op:'add'}) which surfaces UPSTREAM_FAILURE on
 * exhaustion (§5.2 prefix-class). cli/reindex.mjs Phase 3 has its own
 * retry+checkpoint mechanics. So a qdrant call whose error gets out must not be
 * retried in here as well: that multiplies attempts (4 outer × 4 inner = 16).
 * The two writes whose error stays in here, mergeSurface and supersedePoint, no
 * caller can try again, so they retry themselves. They reach 16 only while qdrant
 * answers reads and refuses every write.
 */

import { randomUUID, createHash } from 'node:crypto';
import { v5 as uuidv5 } from 'uuid';
import { facts as factsOrchestrator } from './facts.mjs';
import { embed as embedOrchestrator } from './embed.mjs';
import { withRequestContext, currentRequestId } from './request-context.mjs';
import { umFactsExtractedTotal, umInbandSupersedeTotal, umInbandSupersedeDurationSeconds } from './metrics.mjs';
import { getLogger, getRequestLogger } from './logger.mjs';
import { isSystemDoc } from './system-docs.mjs';
import { isUsableDate } from './ranking.mjs';
import { assertNoReservedFields, NAMESPACE_UM, IDENTITY_CARRY_FORWARD_FIELDS } from './dedup-constants.mjs';
import { checkContentHashDedup, checkEmbeddingDedup, mergeSurface, mergeSet } from './dedup.mjs';
import { validateLanePersonaSlug } from './default-project.mjs';
import { getRealClient } from './qdrant-client-resolver.mjs';
import { classifyLane as defaultClassifyLane, classifierEnabled as defaultClassifierEnabled } from './lane-classifier.mjs';
import { isAutoSupersedeEnabled, evaluateInBandSupersession, supersedePoint } from './supersede.mjs';
import { parseNumberEnv } from './env-number.mjs';
import { recordCaptureEvent, CAPTURE_EVENTS } from './capture-events.mjs';
import { normalizeReactionMetadata, SIGNAL_EVENTS } from './reaction-signal.mjs';

/**
 * T5 (#159 spec §6): map umAdd's per-fact result events onto the pinned
 * capture.extraction outcome vocabulary. ADD ⇒ stored; DEDUP_MERGED ⇒ deduped;
 * SUPERSEDED_INBAND ⇒ superseded. (abstained is emitted at the zero-facts
 * site; error paths propagate to the caller and are not per-fact outcomes.)
 */
function extractionOutcomeFor(resultEvent) {
  if (resultEvent === 'DEDUP_MERGED') return 'deduped';
  if (resultEvent === 'SUPERSEDED_INBAND') return 'superseded';
  // #279: explicit, not the default arm — a future hardening of unknown
  // events must not silently change the identity path's counters.
  if (resultEvent === 'IDENTITY_UPSERT') return 'stored';
  return 'stored';
}

/**
 * Content hash used across the write path (buildPayload's `hash` field,
 * computeFactId's uuidv5 seed). Exported so siblings that must stay
 * byte-identical with this hashing (e.g. lib/mem0-compat.mjs's R6
 * text-update refresh) reuse it instead of re-declaring the algorithm.
 */
export function md5(s) { return createHash('md5').update(s).digest('hex'); }

/**
 * Compute the deterministic uuidv5 point-ID for a dedup-eligible fact write.
 *
 * Encapsulates the `itemHash + seedSuffix + uuidv5(..., NAMESPACE_UM)` derivation
 * that umAdd uses on the plain-upsert path (lines ~261-266) so external consumers
 * (e.g. the D3.2 batch detector's `supersededBy` field) use exactly the same
 * canonical id formula — prevents silent id drift between writer and detector.
 *
 * Contract: only the dedup-eligible branch. When lane/persona are both absent
 * the suffix is '', reducing to the legacy `${hash}:${userId}` seed so pre-D2
 * IDs are preserved. When either is set, suffix is `:${lane||''}:${persona||''}`.
 *
 * @param {{ userId: string, text: string, lane?: string, persona?: string }} opts
 * @returns {string} uuidv5-derived point ID
 */
export function computeFactId({ userId, text, lane, persona }) {
  const itemHash = md5(text);
  const seedSuffix =
    lane !== undefined || persona !== undefined
      ? `:${lane ?? ''}:${persona ?? ''}`
      : '';
  return uuidv5(`${itemHash}:${userId}${seedSuffix}`, NAMESPACE_UM);
}

/**
 * Deterministic point id for an IDENTITY-addressed ADR write (#279, spec D3:
 * docs/plans/2026-08-23-adr-identity-upsert-spec.md).
 *
 * ⚠ ONE-WAY DOOR — seed format AND content are permanent (pinned by an
 * exact-uuid test in adr-identity-upsert.test.mjs). The JSON-array seed is
 * unambiguous under any field content (a Windows repoPath contains ':';
 * plain concatenation would be ambiguous), and the leading 'adr' kind
 * discriminator leaves room for future identity-addressed record types
 * without perturbing existing ids. `repoPath` is the machine-local absolute
 * toplevel path — a deliberate splits-beat-collisions trade (spec A4);
 * revisit trigger: the first observed cross-device duplicate, surfaced by
 * the legacy-cleanup script's adr_id-grouping report.
 *
 * Input contract (review round: the export invites out-of-module reuse —
 * the T5 cleanup/split-detector script recomputes ids from stored payloads,
 * so the id must be a pure function of the LOGICAL tuple):
 *   - adrId/userId must be non-empty strings — anything else throws rather
 *     than minting a wrong-but-well-formed uuid (JSON.stringify serializes
 *     an undefined array element as null, so a missing adrId would
 *     otherwise silently produce a valid-looking id).
 *   - repoPath is normalized HERE, not at call sites: '' and any
 *     non-string collapse to null, so every caller — the write path, the
 *     cleanup script, a test — derives the same id for the same logical
 *     tuple regardless of how "absent" was spelled.
 *
 * @param {{ userId: string, adrId: string, repoPath?: string|null }} opts
 * @returns {string} uuidv5-derived identity point ID
 */
export function computeAdrIdentityId({ userId, adrId, repoPath }) {
  if (typeof adrId !== 'string' || adrId === '') {
    throw new TypeError('computeAdrIdentityId: adrId (non-empty string) required');
  }
  if (typeof userId !== 'string' || userId === '') {
    throw new TypeError('computeAdrIdentityId: userId (non-empty string) required');
  }
  const normalizedRepoPath = typeof repoPath === 'string' && repoPath !== '' ? repoPath : null;
  return uuidv5(JSON.stringify(['adr', normalizedRepoPath, adrId, userId]), NAMESPACE_UM);
}

/**
 * D1 predicate (#279 spec): identity-addressed treatment applies only to
 * untrusted-path writes carrying type:'adr' with a usable adr_id. The
 * `_systemMigration` exclusion is load-bearing: vault-doc reindexes
 * (memory_capture type:adr → reindexDoc) legitimately carry type:'adr'
 * frontmatter and belong to the doc tier, whose replace-on-reindex
 * machinery is untouched. type:'adr' WITHOUT adr_id has no identity to
 * address and falls through to the content-addressed pipeline unchanged.
 */
function isIdentityAddressed({ metadata, _systemMigration }) {
  return _systemMigration !== true
    && metadata?.type === 'adr'
    && typeof metadata.adr_id === 'string'
    && metadata.adr_id !== '';
}

/**
 * #275 D2 — adr_status → lifecycle intent for the identity path.
 *
 * The suppressing values are the LITERAL strings isRecallable
 * (lib/recallable.mjs) matches; the lockstep is pinned by T2m-9 through the
 * real write path, not by a shared constant (refactoring recallable.mjs
 * would blind T2l's source-extraction tripwire). null = CLEAR intent
 * (Proposed/Accepted); an ABSENT key = unrecognized. Null-prototype table +
 * own-key check because the lookup key is attacker-influenceable frontmatter:
 * a plain-object lookup leaks Object.prototype, so `status: __proto__` would
 * take the suppress branch and assign a non-string to payload.status —
 * resurrecting a suppressed point (same anti-smuggling class as
 * assertNoReservedFields).
 */
const ADR_STATUS_DERIVATION = Object.freeze(Object.assign(Object.create(null), {
  superseded: 'superseded',
  deprecated: 'deprecated',
  rejected: 'rejected',
  proposed: null,
  accepted: null,
}));

/**
 * Returns { intent: 'suppress', status } | { intent: 'clear' } |
 * { intent: 'none', unrecognized? } — always an object, never a bare
 * string/null. `unrecognized` is present only for a non-empty string value
 * that matched no table key (the WARN arm); non-string/absent adr_status is
 * silent by design (spec #275 D2 — mirrors adr.identity_skipped's scope).
 */
function deriveAdrLifecycleIntent(adrStatus) {
  if (typeof adrStatus !== 'string') return { intent: 'none' };
  const normalized = adrStatus.trim().toLowerCase();
  // Normalized-empty (covers '' AND whitespace-only) is the silent no-signal
  // arm, not the WARN arm — a blank is not an authored token (review).
  if (normalized === '') return { intent: 'none' };
  if (!Object.prototype.hasOwnProperty.call(ADR_STATUS_DERIVATION, normalized)) {
    return { intent: 'none', unrecognized: adrStatus };
  }
  const mapped = ADR_STATUS_DERIVATION[normalized];
  return mapped === null ? { intent: 'clear' } : { intent: 'suppress', status: mapped };
}

/**
 * #279 identity-addressed ADR write (spec D1–D7,
 * docs/plans/2026-08-23-adr-identity-upsert-spec.md). Module-level rather
 * than inline in umAdd (review round): the generic machinery — retrieve →
 * carry → union → full-replace upsert → counters — is what a second
 * identity-addressed record type would reuse, and its four spread-order-
 * sensitive merge steps must not be copy-paste material.
 *
 * The authored record registers VERBATIM (never facts(): extraction can
 * return 0 or N facts, neither maps onto one identity, and it paraphrases
 * authored titles — #277's measured hazard) at a deterministic identity id,
 * unpartitioned (D4: the R1-B1 gate then keeps authored records out of
 * auto-supersession, which #272 measured resolving backwards), and is
 * idempotently FULL-REPLACED on every sync with the
 * IDENTITY_CARRY_FORWARD_FIELDS carry (see that constant's docblock for
 * the preservation rationale).
 *
 * #275: after the carry, the server-managed `status` is DERIVED from the
 * posted adr_status (deriveAdrLifecycleIntent + the precedence block below)
 * so a retired ADR actually leaves recall, dedup targeting, and D3
 * candidacy. For derivation-owned state, status is a pure function of
 * frontmatter — un-suppression = flip frontmatter + re-sync; mechanism
 * demotions (provenance-bearing) stay one-way. Spec:
 * docs/plans/2026-08-31-adr-status-derivation-spec.md D1-D5.
 */
async function performIdentityUpsert({
  memory, text, userId, metadata, stagedMetadata, surface, stampValidFrom,
  infer, hasReactionSignal, logger, metrics,
  _qdrantClient, _embedProviderOverride,
}) {
  const collection = memory.config.vectorStore.config.collectionName;
  const client = _qdrantClient ?? await getRealClient(memory);
  const { vector } = await embedOrchestrator(text, { _providerOverride: _embedProviderOverride, metrics });
  const id = computeAdrIdentityId({ userId, adrId: metadata.adr_id, repoPath: metadata.repo_path });

  // D6: retrieve-before-upsert, fail CLOSED. A retrieve ERROR propagates
  // (the caller's withRetry wrap and the operator's visible re-run are the
  // recovery path) — and so does an UNRECOGNIZED response shape (review
  // round: only a thrown retrieve failed closed before; a wrapper/client
  // returning {points:[...]} or garbage silently read as a MISS, which
  // re-dates and resurrects — the exact outcome fail-closed forbids).
  // Tolerated shapes mirror fetchScopedPoint (mem0-compat.mjs): the
  // qdrant-js bare array, or the REST {points:[...]} envelope.
  const retrieved = await client.retrieve(collection, { ids: [id], with_payload: true });
  const points = Array.isArray(retrieved)
    ? retrieved
    : (Array.isArray(retrieved?.points) ? retrieved.points : null);
  if (points === null) {
    throw new Error('umAdd identity write: unrecognized retrieve response shape — failing closed (carry-forward cannot be verified)');
  }
  const record = points[0];
  if (record !== undefined && (record === null || typeof record.payload !== 'object' || record.payload === null)) {
    throw new Error('umAdd identity write: retrieved point has no payload — failing closed (carry-forward cannot be verified)');
  }
  const prior = record?.payload ?? null;

  // #317: an ADR's truth time is its DECISION date. `decided_at` is the ADR
  // helper's field (create-adr.sh) and is deliberately never read by the
  // supersession-direction rule (#316, spec §3.3 item 5: it is not reserved and
  // lands on any write through the metadata spread), so the sanctioned path is
  // to route it INTO `valid_from` here — the one write that knows the record
  // is an ADR. Precedence: a usable caller-supplied valid_from still wins (RC2
  // parity); then a usable decided_at; then the carry / stamp path below,
  // exactly as before. Re-serialised (toISOString) so a date-only
  // `2026-04-16` lands as the same UTC instant the direction rule computes
  // from it. Ranking reads valid_from and nothing else (spec D-h), so an ADR
  // now ranks and supersedes by when it was decided, not when it was synced —
  // the #276 live pair (ADR-0008 retired 2026-08-18 vs ADR-0004 decided
  // 2026-04-16, registered 1.5 s apart in the opposite order) resolves
  // correctly from the write path alone. Zone caveat (the same one the #276
  // spec accepts for valid_from): an ISO date-only or Z-suffixed decided_at is
  // UTC; a non-ISO or zone-less date-time string parses in the process's local
  // zone, so the routed instant would depend on the syncing host. The shipped
  // helper (create-adr.sh) writes Z-suffixed ISO on create and copies the
  // frontmatter value on sync.
  const callerValidFrom = isUsableDate(stagedMetadata?.valid_from);
  const decidedFrom = !callerValidFrom && isUsableDate(stagedMetadata?.decided_at)
    ? new Date(stagedMetadata.decided_at).toISOString()
    : null;
  const truthMetadata = decidedFrom !== null ? { ...stagedMetadata, valid_from: decidedFrom } : stagedMetadata;
  const base = buildPayload({
    userId,
    text,
    metadata: truthMetadata,
    surface,
    lane: undefined,   // D4: unpartitioned by construction; caller lane/persona dropped
    persona: undefined,
    stampValidFrom,
    trustedServerPath: false,
  });
  // D5 carry-forward, applied AFTER buildPayload returns (buildPayload
  // writes `createdAt: nowIso` after its metadata spread with no guard —
  // see IDENTITY_CARRY_FORWARD_FIELDS' docblock for the full rationale).
  // Value-presence (`!= null`) gates each carry. valid_from is the one
  // guarded exception (review round): buildPayload's RC2 guard admits a
  // USABLE caller-supplied valid_from into `base`, and an unconditional
  // carry would silently discard that deliberate event-time correction —
  // the same posted-value-never-lands class #279 fixes. The carry wins
  // only when the caller did not supply a usable value.
  const carry = {};
  if (prior) {
    for (const field of IDENTITY_CARRY_FORWARD_FIELDS) {
      // #317: a routed decided_at is a caller-known truth time too — the carry
      // must not put the prior's registration instant back over it.
      if (field === 'valid_from' && (callerValidFrom || decidedFrom !== null)) continue;
      if (prior[field] != null) carry[field] = prior[field];
    }
  }
  // Set-field unions via dedup.mjs's mergeSet — the same helper the
  // DEDUP_MERGED path uses, so union semantics cannot diverge between the
  // two paths (and its Array.isArray guard rides along).
  const surfacesUnion = mergeSet(prior?.surfaces, surface);
  const projectsUnion = mergeSet(prior?.projects, metadata?.project);
  const payload = {
    ...base,
    ...carry,
    ...(surfacesUnion ? { surfaces: surfacesUnion } : {}),
    ...(projectsUnion ? { projects: projectsUnion } : {}),
  };
  // #275 D3 — derive the server-managed `status` from the operator-authored
  // adr_status, AFTER the carry (a carried prior 'current' would clobber a
  // buildPayload-time derivation — the exact posted-value-never-lands class
  // #279 fixed). Precedence: SUPPRESS always wins; CLEAR wins only over
  // derivation-owned suppression — a BARE carried status with no demotion
  // provenance (supersededBy/supersededAt/invalidated_at all absent). A bare
  // suppressing status on an identity point can only be this derivation's own
  // prior output (D3 auto-supersession is partition-gated and identity points
  // are unpartitioned; memory_supersede's forward action needs a vault doc),
  // so re-deriving it from current frontmatter is a full-replace of a derived
  // value, not a resurrection. Mechanism demotions stay one-way under sync.
  // The derivation writes status ONLY — never supersededAt/supersededBy:
  // bare-ness IS its provenance marker (spec #275 D4).
  const derived = deriveAdrLifecycleIntent(metadata?.adr_status);
  const provenanceClear = payload.supersededBy == null
    && payload.supersededAt == null
    && payload.invalidated_at == null;
  const clearBlocked = derived.intent === 'clear' && !provenanceClear;
  // Where valid_from came from, for the log line (#317): identifiers only.
  const validFromSource = callerValidFrom ? 'caller'
    : decidedFrom !== null ? 'decided_at'
      : prior?.valid_from != null ? 'carry' : 'stamp';
  if (derived.intent === 'suppress') {
    payload.status = derived.status;
  } else if (derived.intent === 'clear' && provenanceClear) {
    payload.status = 'current';
  } else if (derived.unrecognized !== undefined) {
    // Operator-authored metadata value, not corpus text — loggable. Exactly
    // one WARN per call (T2g's warn-count discipline).
    logger.warn(
      { event: 'adr.status_unrecognized', adr_id: metadata.adr_id, adr_status: derived.unrecognized },
      'unrecognized adr_status — no lifecycle derivation applied (recognized bare tokens: Proposed/Accepted/Superseded/Deprecated/Rejected)',
    );
  }
  logger.info(
    // Identifiers only — never text/data (logs are an egress surface).
    // adrStatusIntent/clearBlocked/status make the clear-blocked outcome
    // distinguishable from a suppress at the log (spec #275: "flipped back to
    // Accepted, re-synced, still hidden" must be a one-line diagnosis).
    {
      event: 'adr.identity_write', id, adr_id: metadata.adr_id, hadPrior: prior !== null,
      adrStatusIntent: derived.intent, clearBlocked, status: payload.status ?? null,
      validFromSource,
    },
    'identity-addressed ADR write (verbatim, dedup-bypassed, full-replace upsert)',
  );
  await client.upsert(collection, { points: [{ id, vector, payload }] });

  // T5 counters: this path is untrusted-only by construction (D1 excludes
  // _systemMigration), so the capture.extraction row always emits. The
  // #187 signal.reaction row mirrors the main path's per-reacted-call emit
  // (review round: skipping it silently undercounted the #215 stored+
  // reacted counts for any reacted write carrying ADR metadata).
  recordCaptureEvent({
    surface,
    project: metadata?.project,
    event: CAPTURE_EVENTS.EXTRACTION,
    outcome: extractionOutcomeFor('IDENTITY_UPSERT'),
  });
  if (infer && hasReactionSignal) {
    recordCaptureEvent({
      surface,
      project: metadata?.project,
      event: SIGNAL_EVENTS.REACTION,
      outcome: 'stored',
    });
  }
  return { results: [{ id, memory: text, event: 'IDENTITY_UPSERT' }] };
}

function buildPayload({ userId, text, metadata, surface, lane, persona, stampValidFrom, trustedServerPath }) {
  // Capture metadata.project BEFORE the flatten-spread so we can ALSO seed
  // the `projects` Set field. Both forms (scalar + Set) coexist for backward
  // compat — existing project-scoped readers use the scalar; new readers
  // prefer the Set (D1 spec §4.4, DP2 Option C).
  //
  // D2 §4.1: `metadata` arg here is ALREADY-CLEANED — umAdd's entry strips
  // `lane` and `persona` out of the caller's metadata before invoking
  // buildPayload, then passes the validated values via explicit lane/persona
  // params. The conditional spread below adds them back ONLY when set, so
  // caller `metadata: { lane: null }` produces a payload with NO `lane` key
  // (locks the anti-goal "Omitted lane/persona are stored as absent payload
  // keys, not null/empty/default").
  const projectScalar = metadata?.project;
  const surfaces = surface ? [surface] : undefined;
  const projects = projectScalar ? [projectScalar] : undefined;
  const nowIso = new Date().toISOString();
  return {
    ...metadata,                       // FLATTENED (mem0 convention) — load-bearing
    userId,                            // CAMELCASE — mem0's createFilter uses raw key
    data: text,
    hash: md5(text),
    createdAt: nowIso,                 // CAMELCASE — match mem0
    // Write-side event time — the ONLY field temporal ranking resolves.
    // ONE nowIso shared with createdAt so `valid_from === createdAt` is
    // byte-exact and assertable (VF1).
    // The GUARD, not the spread ordering, is what preserves a usable caller
    // value: `...metadata` is spread ABOVE, so without `!isUsableDate` this
    // would clobber it. RC2 pins that.
    ...(stampValidFrom && !isUsableDate(metadata?.valid_from) ? { valid_from: nowIso } : {}),
    ...(lane !== undefined ? { lane } : {}),
    ...(persona !== undefined ? { persona } : {}),
    ...(surfaces ? { surfaces } : {}),
    ...(projects ? { projects } : {}),
    dedupCount: 1,
    dedupVersion: 1,
    // D3.1 §3.2: on the TRUSTED server path (_systemMigration — vault reindex
    // and bulk import) a vault-authored lifecycle status is AUTHORITATIVE and
    // must survive. assertNoReservedFields already exempts `status` there for
    // exactly this reason; an unconditional 'current' here silently undid that
    // exemption and RESURRECTED every deprecated/superseded doc on reindex:
    // memory_forget wrote status:deprecated to the vault, reindexDoc fed the
    // file back through umAdd, and the doc returned to the index as current —
    // so forgetting appeared to succeed and changed nothing a reader could see.
    // Untrusted callers are unaffected: they cannot reach this line carrying a
    // status at all, because assertNoReservedFields rejects it first.
    // Mirrors the valid_from guard above — the GUARD, not the spread ordering,
    // is what preserves a caller value.
    status: trustedServerPath && typeof metadata?.status === 'string' && metadata.status
      ? metadata.status
      : 'current',
  };
}

/**
 * Compute dedup-eligibility per spec §4.5.1 step 2.
 * Independent of `infer` — see DP6/DP7 in spec.
 */
function computeDedupEligible({ metadata, _systemMigration }) {
  // Default ON since v1.1 flag-flip (PR #76 landed the empirical τ=0.84 default;
  // this PR flips the runtime gate from opt-in to opt-out). Setting
  // UM_DEDUP_ENABLED='false' is the only way to disable; any other value
  // (including unset, '', 'true', '1') keeps dedup ON.
  if (process.env.UM_DEDUP_ENABLED?.trim() === 'false') return false;
  if (isSystemDoc({ metadata })) return false;
  if (_systemMigration === true) return false;
  return true;
}

function dedupEmbeddingThreshold() {
  // Default 0.84 derived from a 50-pair labeled eval against text-embedding-3-small
  // (F_0.5=0.77 at τ=0.84, plateau midpoint of 8-τ band where precision saturates
  // at 1.0). See docs/architecture/dedup.md. Keep in lockstep with
  // server/.env.example UM_DEDUP_EMBEDDING_THRESHOLD and the T2 assertion in
  // server/test/dedup.test.mjs. It is also the in-band supersession band's floor, so it
  // reads like every supersession knob: not wholly numeric → no override (parseNumberEnv).
  return parseNumberEnv(process.env.UM_DEDUP_EMBEDDING_THRESHOLD) ?? 0.84;
}

export async function umAdd({
  memory,
  text,
  userId,
  metadata = {},
  infer = true,
  surface,                  // D1: caller-provided surface label (e.g., 'claude-code', 'mcp')
  _systemMigration,         // D1: server-internal seam — bulk-import / reindex bypass
  // T12 seams:
  _factsProviderOverride,
  _embedProviderOverride,
  _qdrantClient,
  metrics,
  // T15 seams:
  _factsCounter,
  _logger,
  // Gap-5 P1 seams:
  _classifyLane,
  _laneClassifierEnabled,
  // Gap-5 P3 seams (ADR-0007 Option C):
  _judgeContradiction,
  _supersedePoint,
  _autoSupersedeEnabled,
} = {}) {
  if (!memory?.config?.vectorStore?.config?.collectionName) {
    throw new Error('umAdd: memory.config.vectorStore.config.collectionName required');
  }
  if (!userId) throw new Error('umAdd: userId required');
  if (typeof text !== 'string' || text.length === 0) throw new Error('umAdd: text required');

  // D1 §4.5.1 step 1 — reserved-field guard.
  // Runs OUTSIDE withRequestContext (line below) so caller-input errors don't
  // acquire a request-id child logger context — they're the caller's bug, not
  // a downstream-system error class.
  // trustedServerPath:true on the _systemMigration path exempts the 3 D3.1-managed
  // supersession-state fields (status/supersededBy/supersededAt) so vault-authored
  // docs carrying frontmatter `status:` survive reindex (spec §2 / §3.2 fix).
  assertNoReservedFields(metadata, { trustedServerPath: _systemMigration === true });

  // D2 §4.1 — stage out + validate lane/persona BEFORE any side effect so the
  // metadata-spread in buildPayload doesn't leak null/undefined values into
  // the payload. Validation throws INPUT_INVALID-enveloped errors per spec
  // R5 ("both must validate before either is persisted"). Same caller-input
  // error class as assertNoReservedFields — runs OUTSIDE withRequestContext.
  const {
    lane: _rawLane,
    persona: _rawPersona,
    ...metadataMinusLanePersona
  } = metadata;
  const lane = validateLanePersonaSlug({ value: _rawLane, fieldName: 'lane' });
  const persona = validateLanePersonaSlug({ value: _rawPersona, fieldName: 'persona' });

  // #187: normalize client-supplied reaction metadata in the same staging step
  // (never throws — invalid reaction fields are dropped/clamped, not rejected;
  // see reaction-signal.mjs for the contract). Post-normalization, a present
  // reaction_count is guaranteed valid — that presence is the signal.reaction
  // emit condition below (infer:true only; the event records the extraction
  // ADMISSION verdict, and the compat verbatim path calls umAdd per-message).
  const stagedMetadata = normalizeReactionMetadata(metadataMinusLanePersona);
  const hasReactionSignal = Number.isInteger(stagedMetadata.reaction_count);

  const collection = memory.config.vectorStore.config.collectionName;
  const factsCounter = _factsCounter ?? umFactsExtractedTotal;
  // Bind request_id (from outer ALS store) into the logger child so the
  // facts.empty INFO line carries the trigger context. The project's pino
  // config has no global ALS mixin (logger.mjs:113-126) — operators
  // searching by request_id won't find this line otherwise.
  const reqId = currentRequestId();
  const logger = _logger ?? (reqId ? getRequestLogger(reqId) : getLogger());

  // D1 §4.5.1 step 2 — dedup-eligibility short-circuit. Computed once per
  // umAdd call; applies uniformly to all extracted facts (or the single
  // raw-text item when infer:false).
  const dedupEligible = computeDedupEligible({ metadata, _systemMigration });
  const dedupThreshold = dedupEligible ? dedupEmbeddingThreshold() : null;

  // Gap-5 lane-classifier seam (resolved once per call). P4 flipped the default to
  // OPT-OUT (mirrors UM_DEDUP_ENABLED / UM_AUTOSUPERSEDE_ENABLED): env UNSET or any
  // value except 'false' → ACTIVE (classify + write the lane); env 'false'
  // (whitespace-trimmed) → inert. The prior 3-state shadow ENV value is removed; the
  // SHADOW path (classify but don't write) now survives only via the
  // _laneClassifierEnabled:false test seam. classifierEngaged (run the classifier at
  // all) and laneClassifierEnabled (write the result) share the SAME env predicate —
  // classifierEnabled() — so the two gates are in LOCKSTEP by construction (the #1 P4
  // footgun: they can never drift). A test seam (_classifyLane / _laneClassifierEnabled)
  // engages the pipeline directly regardless of env.
  const classifyLaneFn = _classifyLane ?? defaultClassifyLane;
  const laneClassifierEnabled = _laneClassifierEnabled ?? defaultClassifierEnabled();
  const classifierEngaged =
    _classifyLane !== undefined ||
    _laneClassifierEnabled !== undefined ||
    defaultClassifierEnabled();
  // `_systemMigration` (reindex / bulk import) and system docs are both
  // "not authoritative for this write": they neither classify a lane nor mint
  // an event time. ONE expression, TWO named policies — so a future change to
  // either cannot silently alter the other.
  const notAuthoritativeWrite = _systemMigration === true || isSystemDoc({ metadata });
  const classifySkip = notAuthoritativeWrite;
  const stampValidFrom = !notAuthoritativeWrite;

  // A doc's event time is owned by its own frontmatter, so we never mint one
  // for it (that is the point of the guard above). The cost is that a doc
  // indexed WITHOUT `valid_from` is permanently ungradeable by temporal
  // ranking and nothing reports it — the exact silent failure this field
  // exists to remove. The stamp cannot close that hole; this warn does.
  //
  // Keyed on `_systemMigration` specifically, NOT notAuthoritativeWrite:
  // system docs are the OTHER arm and have no meaningful event time, so
  // warning about them would be pure noise.
  //
  // Placed here because this is the one point where both the path and the
  // value are known. It covers all four index paths uniformly (reindexDoc,
  // POST /api/reindex — which does NOT call reindexDoc but inlines the logic
  // and calls umAdd directly — cli/reindex.mjs and cli/mem0-import.mjs).
  // One warn per umAdd call: every _systemMigration caller passes infer:false
  // and calls umAdd once per document, so per-call IS per-document here.
  if (_systemMigration === true && !isUsableDate(metadata?.valid_from)) {
    logger.warn(
      {
        event: 'valid_from.missing_on_index',
        // Identifiers ONLY — never `text`, `data`, or any fact body. Logs are
        // an egress surface and corpus content stays local. `metadata.id` is
        // genuinely absent on bulk import (buildImportMetadata returns
        // {mem0_id, category, imported_at}), so the fallback is live.
        id: metadata?.id ?? metadata?.mem0_id ?? null,
        collection,
        surface: surface ?? null,
      },
      // Must say what to DO — and must NOT suggest re-indexing, which is
      // forbidden while the #215 measurement frame is open.
      'indexed document has no usable valid_from; add `valid_from:` to the document frontmatter',
    );
  }

  // Gap-5 P3: write-time in-band supersession seam (ADR-0007 Option C), resolved
  // once per call. The inline judge is left to evaluateInBandSupersession's own
  // default (judgeContradiction) unless a test injects _judgeContradiction.
  const autoSupersedeEnabled = _autoSupersedeEnabled ?? isAutoSupersedeEnabled();
  const supersedeFn = _supersedePoint ?? supersedePoint;

  return withRequestContext({ id: currentRequestId(), userId, collection, infer }, async () => {
    // #279 identity-addressed ADR writes — content dedup is the wrong
    // primitive for a record whose body is stable while its lifecycle
    // changes (the exact mechanism that made /adr sync a silent no-op).
    // Entry guards (assertNoReservedFields, lane/persona validation)
    // already ran above; the branch cannot bypass them. Full mechanism in
    // performIdentityUpsert's docblock.
    if (isIdentityAddressed({ metadata, _systemMigration })) {
      return performIdentityUpsert({
        memory, text, userId, metadata, stagedMetadata, surface, stampValidFrom,
        infer, hasReactionSignal, logger, metrics,
        _qdrantClient, _embedProviderOverride,
      });
    }
    // Diagnosability (review round): a type:'adr' write whose adr_id is
    // present but not a usable string (e.g. a JSON number — a natural
    // client mistake) falls through to content-addressing, which is the
    // exact #279 silent-divergence hazard. Leave a breadcrumb.
    if (_systemMigration !== true && metadata?.type === 'adr' && metadata?.adr_id != null) {
      logger.warn(
        { event: 'adr.identity_skipped', adrIdType: typeof metadata.adr_id, decidedAtRouted: false },
        'type:adr write with a non-string or empty adr_id — falling through to the content-addressed pipeline (decided_at is not routed into valid_from there; #317)',
      );
    }

    let items;
    if (infer) {
      const factsResult = await factsOrchestrator(text, { _providerOverride: _factsProviderOverride, metrics });
      const extractedFacts = factsResult.facts ?? [];
      factsCounter.inc(
        { provider: factsResult.provider, model: factsResult.model },
        extractedFacts.length,
      );
      if (extractedFacts.length === 0) {
        logger.info({ event: 'facts.empty', userId, collection, textLength: text.length }, 'umAdd: facts() extracted zero');
      }
      items = extractedFacts;
    } else {
      items = [text];
    }

    if (items.length === 0) {
      // T5 (#159 spec §6): the extractor looked and found nothing memorable —
      // the arc's motivating "abstained" signal (stored vs abstained vs deduped).
      // _systemMigration (reindex / bulk import) emits NO capture.* counters.
      if (_systemMigration !== true) {
        recordCaptureEvent({
          surface,
          project: metadata?.project,
          event: CAPTURE_EVENTS.EXTRACTION,
          outcome: 'abstained',
        });
        // #187: a human-reacted exchange the extractor abstained away — the
        // counter row IS the record (nothing persists to the payload on this
        // path); this outcome is the future gate-change question's data.
        if (hasReactionSignal) {
          recordCaptureEvent({
            surface,
            project: metadata?.project,
            event: SIGNAL_EVENTS.REACTION,
            outcome: 'abstained',
          });
        }
      }
      return { results: [] };
    }

    // Hoist client construction OUT of the per-item loop. infer:true with N
    // extracted facts would otherwise allocate N QdrantClient transports
    // (round-1 PR review Minor #1).
    const client = _qdrantClient ?? await getRealClient(memory);

    const results = [];
    for (const item of items) {
      const { vector } = await embedOrchestrator(item, { _providerOverride: _embedProviderOverride, metrics });

      // Gap-5: per-fact lane auto-classification. Reuses `vector` (no re-embed of
      // the fact); caller-supplied `lane` wins; fail-safe (never fails the write).
      // Engaged when classifierEngaged (P4 default: env not 'false'): ACTIVE writes
      // the classified lane; the SHADOW branch (classify but don't write, via the
      // _laneClassifierEnabled:false test seam) logs the would-be lane only. The
      // prototype build threads the SAME embed seam as the fact (same vector space
      // in prod; hermetic under the test embed override).
      let itemLane = lane;
      if (classifierEngaged && itemLane === undefined && !classifySkip) {
        try {
          const { lane: classified, score } = await classifyLaneFn(vector, {
            _logger: logger,
            _embedFn: (t) => embedOrchestrator(t, { _providerOverride: _embedProviderOverride, metrics }),
          });
          if (laneClassifierEnabled) {
            // `null` = classifier's "leave unpartitioned" — normalize to `undefined`
            // so the four sinks treat it as ABSENT (no `lane:null` payload key, the
            // `is_empty` dedup arm, and the legacy point-ID shape). Persisting
            // `lane:null` would break the no-null-payload invariant + dedup + ID determinism.
            itemLane = classified ?? undefined;                                        // active: apply (null→absent)
          } else {
            logger.info({ event: 'lane.shadow', wouldBe: classified ?? null, score }, 'lane classifier shadow'); // observe-only
          }
        } catch (err) {
          // Defense-in-depth: classifyLane is contract-fail-safe, but a classifier
          // fault must NEVER fail the user's write (spec §3.4). Leave itemLane = lane.
          logger.warn({ event: 'lane.classify_seam_error', err: err?.message }, 'lane classify seam error; writing unpartitioned');
        }
      }

      const itemHash = md5(item);
      const itemProject = metadata?.project;

      // D1 dedup hook — Layer 1 (hash) → Layer 2 (embedding). Only runs
      // when dedup-eligible (flag on, not system-doc, not migration).
      // Fail-soft: any dedup-query error logs+metrics inside dedup.mjs's
      // instrumented() wrapper and rethrows; we catch here and fall through
      // to plain upsert per spec §4.6.
      // Gap-5 P3 (ADR-0007 Option C): set iff a supersede-eligible in-band
      // contradiction defers the keep-older merge — the older point id to demote
      // AFTER the newer fact is upserted as status:current below.
      let supersedeOlderId;
      if (dedupEligible) {
        try {
          let hit = await checkContentHashDedup({
            client, collection, userId, hash: itemHash, lane: itemLane, persona,
          });
          // Only a Layer-2 EMBEDDING hit is eligible for in-band supersession: a
          // Layer-1 hash hit is exact text (a true duplicate), never a contradiction.
          let embeddingHit = null;
          if (!hit) {
            embeddingHit = await checkEmbeddingDedup({
              client, collection, userId, vector, threshold: dedupThreshold, lane: itemLane, persona,
            });
            hit = embeddingHit;
          }
          if (hit) {
            // ADR-0007 Option C: a phrasing-similar contradiction can land in the
            // embedding-dedup band. Decide inline whether to DEFER to supersession.
            // The judge fires only for the supersede-eligible in-band slice.
            const inbandStartNs = process.hrtime.bigint();
            const decision = embeddingHit
              ? await evaluateInBandSupersession({
                  score: embeddingHit.score,
                  olderText: embeddingHit.payload?.data,
                  newerText: item,
                  lane: itemLane,
                  persona,
                  bandFloor: dedupThreshold,
                  // #276: recorded truth time of both sides. The incoming side reads the
                  // STAGED metadata — the object buildPayload will persist — so the decision
                  // mirrors the record. assertedAt is this decision's instant; buildPayload
                  // takes its own clock read moments later, so the persisted stamp is a few
                  // ms after it (harmless: only strict inequalities depend on it).
                  olderTruth: { valid_from: embeddingHit.payload?.valid_from },
                  newerTruth: { valid_from: stagedMetadata?.valid_from, assertedAt: new Date().toISOString() },
                  enabled: autoSupersedeEnabled,
                  _judge: _judgeContradiction,
                })
              : { supersede: false, judged: false };
            // p99 telemetry (v1.5.0 band-widening closeout): record the in-band JUDGE latency
            // ONLY when the inline judge actually ran. Pair with um_inband_supersede_total
            // (frequency) to see the write-path latency the wider band added.
            if (decision.judged) {
              try { umInbandSupersedeDurationSeconds.observe(Number(process.hrtime.bigint() - inbandStartNs) / 1e9); } catch { /* obs fail-safe */ }
            }
            if (decision.supersede) {
              // Defer the keep-older merge: fall through to upsert the newer fact
              // as its own status:current point; demote the older one post-upsert.
              supersedeOlderId = embeddingHit.id;
              // Audit the write-time supersession decision (parity with the
              // session-end digest, which records confidence + reasoning).
              logger.info(
                {
                  event: 'inband_supersede.confirmed',
                  olderId: embeddingHit.id,
                  score: embeddingHit.score,
                  confidence: decision.confidence,
                  reasoning: decision.reasoning,
                },
                'in-band contradiction confirmed; newer fact will supersede the older point',
              );
            } else {
              if (decision.judged && decision.verdict?.failCause === 'invoke-error') {
                // The judge call itself failed (model migration Phase B, spec R1): keep-older
                // like a decline, but counted apart — a dead judge read as "declined" before,
                // which left a model shutdown invisible. A parse-fail stays a decline.
                try { umInbandSupersedeTotal.inc({ outcome: 'judge_error' }); } catch { /* obs fail-safe */ }
                logger.warn(
                  { event: 'inband_supersede.judge_error', olderId: embeddingHit.id, score: embeddingHit.score },
                  'in-band contradiction judge call failed; keep-older merge',
                );
              } else if (decision.judged) {
                // Judge was consulted (eligible+in-band) but declined → keep-older.
                try { umInbandSupersedeTotal.inc({ outcome: 'declined' }); } catch { /* obs fail-safe */ }
              } else if (decision.direction !== null && decision.direction !== undefined) {
                // #276: in-band and eligible, but the direction check abstained BEFORE the
                // judge (stored-newer / stored-future / incoming-future / ambiguous). The only signal of a
                // denied supersession — carries everything a counter would have.
                logger.info(
                  {
                    event: 'inband_supersede.direction_abstained',
                    olderId: embeddingHit.id,
                    score: embeddingHit.score,
                    direction: decision.direction,
                    incomingAt: decision.incomingAt,
                    storedAt: decision.storedAt,
                  },
                  'in-band direction abstained; keep-older merge',
                );
              }
              const merged = await mergeSurface({
                client, collection, existingPoint: hit, newSurface: surface, newProject: itemProject,
              });
              results.push(merged);
              continue;  // skip upsert — dedup-merge took its place
            }
          }
        } catch (err) {
          // Already logged + metric'd inside dedup.mjs; fall through to upsert.
          // Bound the per-item error count via the existing instrumented() metric.
          // (no rethrow — fail-soft per spec §4.6)
        }
      }

      // Plain upsert path. Point-ID: deterministic uuidv5 if dedup-eligible
      // (TOCTOU-resistant per DP8 / R3), else randomUUID for legacy parity.
      // NB: hash FIRST then ':' then userId. md5 is always 32 hex chars
      // [0-9a-f], so the partition is unambiguous regardless of userId chars
      // (e.g., a userId containing ':' cannot produce a collision because the
      // hash prefix is always exactly 32 hex chars, never overlapping with the
      // userId tail). Closes security-review H1 (forward-compat for any
      // future multi-tenant deployment that may permit ':' in userId).
      //
      // D2 §4.7: extend the seed with `:${lane||''}:${persona||''}` ONLY when
      // at least one of those fields is set, so writes with neither field
      // reduce to the legacy `${hash}:${userId}` shape (preserves dedup-
      // eligible IDs for pre-D2 points). Concurrent identical writes with
      // distinct (lane, persona) values get distinct point IDs — the partition
      // collides on write per-tuple.
      const id = dedupEligible
        ? computeFactId({ userId, text: item, lane: itemLane, persona })
        : randomUUID();
      const point = {
        id,
        vector,
        payload: buildPayload({
          userId,
          text: item,
          metadata: stagedMetadata,
          surface,
          lane: itemLane,
          persona,
          stampValidFrom,
          trustedServerPath: _systemMigration === true,
        }),
      };
      // Errors propagate raw — outer call sites (mem0-mcp-http) wrap in
      // withRetry({op:'add'}); reindex Phase 3 wraps via runPhase3Rebuild's
      // own retry+checkpoint mechanics (Adv-4 spec).
      await client.upsert(collection, { points: [point] });

      // Gap-5 P3 (ADR-0007 Option C): the newer fact is now persisted as
      // status:current (the load-bearing invariant). If Option C fired, demote the
      // older contradicted point — AFTER the upsert, so a crash in between leaves
      // TWO current points (the accepted D1 keep-both trade-off), never the
      // "no current fact" recall-loss. Fail-soft: a demotion error must NOT fail
      // the user's write (the newer is already current); the session-end detector
      // can still demote the older point on a later run.
      if (supersedeOlderId) {
        try {
          await supersedeFn({ client, collection, id: supersedeOlderId, supersededBy: id });
          try { umInbandSupersedeTotal.inc({ outcome: 'superseded' }); } catch { /* obs fail-safe */ }
          results.push({ id, memory: item, event: 'SUPERSEDED_INBAND', supersededId: supersedeOlderId });
        } catch (err) {
          try { umInbandSupersedeTotal.inc({ outcome: 'demote_error' }); } catch { /* obs fail-safe */ }
          logger.warn(
            { event: 'inband_supersede.demote_error', olderId: supersedeOlderId, newerId: id, err: err?.message },
            'in-band supersession: newer persisted as current, but demoting the older point failed; left for the session-end detector',
          );
          results.push({ id, memory: item, event: 'ADD' });
        }
      } else {
        results.push({ id, memory: item, event: 'ADD' });
      }
    }

    // T5 (#159 spec §6): capture.extraction counters at the facts-result site —
    // the one place per-fact outcomes are known (stored / deduped / superseded).
    // Emitted INSIDE the shared lib so MCP memory_add, /api/add, and mem0-compat
    // writes count uniformly. _systemMigration calls emit NO capture.* counters
    // (a reindex of thousands of docs must not spike the freshness signal).
    // Fire-and-forget: recordCaptureEvent never throws.
    if (_systemMigration !== true) {
      for (const r of results) {
        recordCaptureEvent({
          surface,
          project: metadata?.project,
          event: CAPTURE_EVENTS.EXTRACTION,
          outcome: extractionOutcomeFor(r.event ?? r.metadata?.event),
        });
      }
      // #187: ONE signal.reaction row per reacted infer:true call — admission
      // verdict 'stored' (the extractor admitted ≥1 fact; per-fact dedup/
      // supersession detail stays on the capture.extraction rows above).
      // infer:false emits nothing: no admission verdict exists there, and the
      // compat R2 verbatim path calls umAdd once PER MESSAGE — emitting would
      // mint N rows for one reacted exchange.
      if (infer && hasReactionSignal) {
        recordCaptureEvent({
          surface,
          project: metadata?.project,
          event: SIGNAL_EVENTS.REACTION,
          outcome: 'stored',
        });
      }
    }
    return { results };
  });
}
