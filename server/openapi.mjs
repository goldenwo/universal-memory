/**
 * OpenAPI 3.1 spec generator for universal-memory.
 *
 * Generated programmatically so the spec cannot drift from the runtime.
 * Every shape defined here is sourced from server/mem0-mcp-http.mjs — if you
 * change a route's request/response shape there, update the spec here and
 * confirm server/test/openapi.test.mjs still passes.
 *
 * Served at: GET /openapi.yaml  (see mem0-mcp-http.mjs)
 * Downstream consumer: ChatGPT Custom GPT Actions (Phase D Task D2).
 *
 * Exports:
 *   - generateOpenAPISpec(): string             -> YAML text (full spec)
 *   - generateCustomGPTActionsSpec(): string    -> YAML text (trimmed subset
 *     for ChatGPT Custom GPT Actions — only /api/search (POST), /api/state/{project},
 *     /api/add, /api/delete, /api/recent/{project}; no /mcp, no /health, no 5xx
 *     responses, schemas pruned to only those referenced by the 5 kept routes.)
 */

import YAML from 'yaml';

import { providers, supportingProviders } from './lib/provider/registry.mjs';
import { SERVER_VERSION } from './lib/version.mjs';
import { PROJECT_SLUG_RE } from './lib/default-project.mjs';

// The published slug pattern IS the enforced one (lookahead-free, so any regex dialect).
const SLUG = PROJECT_SLUG_RE.source;

// ---------------------------------------------------------------------------
// Provider enums — auto-derived from registry (spec §3.1 #5)
// ---------------------------------------------------------------------------
//
// Per spec §3.1 #5: provider enums in OpenAPI are NOT hand-maintained — they
// must derive from `lib/provider/registry.mjs` so adding a new provider in
// one place propagates automatically. The drift-detection test in
// server/test/openapi-provider-enums.test.mjs asserts these stay in sync.
//
// Sorted for stability — schema diffs and test assertions become deterministic
// across `Object.keys(...)` iteration order quirks.

const ALL_PROVIDERS = Object.keys(providers).sort();
const EMBED_PROVIDERS = supportingProviders('embeddings').sort();
const SUMM_PROVIDERS = supportingProviders('summarizer').sort();
const FACTS_PROVIDERS = supportingProviders('facts').sort();

// ---------------------------------------------------------------------------
// Shared building blocks
// ---------------------------------------------------------------------------

/** Reference helper — shorter than writing `$ref` strings by hand */
function ref(name) {
  return { $ref: `#/components/schemas/${name}` };
}

/**
 * Standard error response envelope returned by server on any 4xx/5xx path.
 * v0.6 unified envelope (spec §5.1): `{ ok: false, error: { code, message,
 * retryable } }`. Every 4xx/5xx response from /api/* and the inner text block
 * of /mcp tool errors uses this shape.
 */
const ERROR_RESPONSE = {
  description: 'Unified §5.1 error envelope',
  content: {
    'application/json': { schema: ref('ErrorResponse') },
  },
};

/** Re-usable 500 response — every route can throw and fall through to the
 *  top-level try/catch which writes the §5.1 envelope with code SERVER_INTERNAL. */
const RESP_500 = {
  500: {
    description: 'Unhandled server error (SERVER_INTERNAL)',
    content: {
      'application/json': { schema: ref('ErrorResponse') },
    },
  },
};

// ---------------------------------------------------------------------------
// components.schemas
// ---------------------------------------------------------------------------

const SCHEMAS = {
  // ── Provider enums (auto-derived from registry; spec §3.1 #5) ────────────
  // These appear as named schemas so OpenAPI consumers can `$ref` them; their
  // `enum` is computed from `supportingProviders(...)` at module load. See the
  // drift-detection test in server/test/openapi-provider-enums.test.mjs.
  EmbeddingProvider: {
    type: 'string',
    enum: EMBED_PROVIDERS,
    description:
      'Embedding provider for the vector index. Drives UM_EMBEDDING_PROVIDER. Must implement embeddings (anthropic excluded — no first-party embeds API). Switching providers requires a reindex: `node cli/reindex.mjs --help` in a checkout (spec §5.6, §6).',
  },

  SummarizerProvider: {
    type: 'string',
    enum: SUMM_PROVIDERS,
    description:
      'Summarizer provider for session-summary generation. Drives UM_SUMMARIZER_PROVIDER. Cross-provider fallback OK (UM_SUMMARIZER_FALLBACK).',
  },

  FactsProvider: {
    type: 'string',
    enum: FACTS_PROVIDERS,
    description:
      'Fact-extraction LLM provider (powers /api/add, memory_add). Drives UM_FACTS_PROVIDER. Optional cross-provider fallback via UM_FACTS_FALLBACK.',
  },

  ErrorResponse: {
    type: 'object',
    description:
      'v0.6 unified error envelope (spec §5.1). Returned on every 4xx/5xx HTTP response from /api/* and inside the text content block of /mcp tool errors. The stable `error.code` uses one of the §5.2 prefix-groups (AUTH_*, INPUT_*, STATE_*, LIMIT_*, UPSTREAM_*, SERVER_*).',
    properties: {
      ok: { type: 'boolean', enum: [false] },
      error: {
        type: 'object',
        description: 'Structured error block per §5.1 wire format.',
        properties: {
          code: {
            type: 'string',
            description: 'Stable §5.2 error code (e.g. INPUT_INVALID, STATE_NOT_FOUND, UPSTREAM_FAILURE).',
            pattern: '^(AUTH|INPUT|STATE|LIMIT|UPSTREAM|SERVER)_',
          },
          message: { type: 'string', description: 'Human-readable error message.' },
          retryable: {
            type: 'boolean',
            description: 'Hint for client retry policy. Retryable codes (LIMIT_RATE_EXCEEDED, STATE_LOCK_CONTENTION, UPSTREAM_FAILURE) are true; everything else is false.',
          },
        },
        required: ['code', 'message', 'retryable'],
      },
    },
    required: ['ok', 'error'],
  },

  McpWriteGatedResponse: {
    type: 'object',
    description:
      'Returned inside MCP tool results when the server is in read-only mode (UM_MCP_WRITE_ENABLED != true). Carries the same §5.1 unified envelope as ErrorResponse — `error.code` is INPUT_INVALID with a message instructing how to enable writes.',
    properties: {
      ok: { type: 'boolean', enum: [false] },
      error: {
        type: 'object',
        properties: {
          code: { type: 'string', enum: ['INPUT_INVALID'] },
          message: { type: 'string' },
          retryable: { type: 'boolean', enum: [false] },
        },
        required: ['code', 'message', 'retryable'],
      },
    },
    required: ['ok', 'error'],
  },

  MemoryMetadata: {
    type: 'object',
    description:
      'Arbitrary metadata attached to a mem0 document. Fields follow UM vault frontmatter conventions. All fields are optional; callers may add custom keys.',
    additionalProperties: true,
    properties: {
      schema_version: { type: 'integer', description: 'UM metadata schema version (always 1 in v0.3)' },
      type: {
        type: 'string',
        description: 'Document type (e.g. session_summary, authored, state, adr)',
      },
      id: {
        type: 'string',
        description: `Stable document id — filename stem without .md. Must match ${SLUG}.`,
      },
      title: { type: 'string' },
      project: { type: 'string', description: `Owning project slug (matches ${SLUG})` },
      status: {
        type: 'string',
        enum: ['current', 'superseded', 'deprecated', 'rejected'],
        description:
          'Document lifecycle state. Search excludes superseded/deprecated/rejected by default.',
      },
      valid_from: {
        type: 'string',
        format: 'date-time',
        description:
          'Truth time: when the fact or document became true (UTC ISO-8601), distinct from when it was written. '
          + 'The server stamps the write instant when the caller supplies no usable value; a usable caller value wins; '
          + 'an identity ADR write (type adr with adr_id) routes decided_at into it. Temporal ranking reads this field and nothing else. '
          + 'Supersession direction compares it on both sides: the side with the later valid_from is the newer one and only an incoming-newer '
          + 'pair can supersede; a stored side without one abstains, and a value on either side more than 5 minutes past the server clock '
          + 'abstains as future (stored-future / incoming-future). The write timestamp (createdAt) and decided_at are never consulted.',
      },
      invalidated_at: {
        type: ['string', 'null'],
        format: 'date-time',
        description: 'When set, the doc is filtered out of search by default.',
      },
      superseded_by: { type: 'string' },
      supersedes: { type: 'array', items: { type: 'string' } },
    },
  },

  MemoryResult: {
    type: 'object',
    description: 'A raw mem0 memory record: the full item of /api/list?full=1. Search and recent send their own full shapes (FullSearchResult, RecentFullResult).',
    properties: {
      id: { type: 'string', description: 'Filename stem from metadata.id when present; falls back to mem0 UUID only when metadata.id is absent' },
      memory: { type: 'string', description: 'The stored text' },
      score: {
        type: 'number',
        description:
          'Relevance score. When UM_TEMPORAL_DECAY=true this is the decayed score: a result with a resolvable event time is scaled by exp(-age/halfLife), and a result WITHOUT one is scaled by an imputed factor — relative to the dated cohort\'s age at the policy quantile when the corpus statistic is available, else exp(-0.25) — rather than left unscaled. When UM_TEMPORAL_QUERY=true and the query resolves a date expression, the window re-rank applies INSTEAD of decay and out-of-window results carry a demotion factor; with decay also enabled, undated results inside the window take the same imputed factor as under decay.',
      },
      metadata: ref('MemoryMetadata'),
      hash: { type: 'string' },
      created_at: { type: ['string', 'null'] },
      updated_at: { type: ['string', 'null'] },
      user_id: { type: 'string', description: 'Snake-case field name as returned by the mem0 library API (application layer). Note: the underlying Qdrant payload stores this as camelCase `userId` per spec §4.3 — mem0 normalises it back to snake_case in getAll()/search() results.' },
    },
  },

  CompactMemoryResult: {
    type: 'object',
    description:
      'Compact memory record returned by default (without ?full=1) from search, list, and recent endpoints. Contains only the most commonly needed fields. Use ?full=1 for the full shape of each route (FullSearchResult for search, MemoryResult for list, RecentFullResult for recent).',
    required: ['id', 'title', 'snippet'],
    properties: {
      id: { type: 'string', description: 'Filename stem from metadata.id when present; falls back to mem0 UUID only when metadata.id is absent' },
      title: { type: 'string', description: 'Document title from metadata.title' },
      snippet: {
        type: 'string',
        description: 'Short text excerpt from the stored memory body',
      },
      score: {
        type: 'number',
        description:
          'Optional relevance score (present on search results; absent on list/recent). When UM_TEMPORAL_DECAY=true this is the decayed score — undated results take an imputed factor (relative to the dated cohort\'s age at the policy quantile when the corpus statistic is available, else exp(-0.25)) rather than being left unscaled; when UM_TEMPORAL_QUERY=true and a date expression resolves, it is the window-re-ranked score instead; with decay also enabled, undated results inside the window take the same imputed factor as under decay.',
      },
    },
  },

  FullSearchResult: {
    type: 'object',
    description: 'A search result in the full shape (?full=1, or full: true in the body): the compact fields with the stored text as `body` instead of a snippet, plus the point metadata.',
    required: ['id', 'title', 'body'],
    properties: {
      id: { type: 'string', description: 'Filename stem from metadata.id when present; falls back to mem0 UUID only when metadata.id is absent' },
      title: { type: 'string', description: 'metadata.title; falls back to metadata.id, then "(untitled)"' },
      score: { type: 'number', description: 'Relevance score, with the same temporal semantics as CompactMemoryResult.score.' },
      body: { type: 'string', description: 'The stored text' },
      metadata: ref('MemoryMetadata'),
    },
  },

  RecentFullResult: {
    type: 'object',
    description: 'A recent authored document in the full shape (?full=1): the compact fields plus the document body.',
    required: ['id', 'title', 'snippet', 'body'],
    properties: {
      id: { type: 'string', description: 'Frontmatter id; falls back to the file stem' },
      title: { type: 'string', description: 'Frontmatter title; falls back to the file stem' },
      snippet: { type: 'string', description: 'Short text excerpt from the document body' },
      body: { type: 'string', description: 'The document body (after its frontmatter)' },
    },
  },

  CompactSearchResponse: {
    type: 'object',
    description: 'Default search/list/recent response envelope with compact items. Use ?full=1 for the full shape of each route instead.',
    required: ['results'],
    properties: {
      results: { type: 'array', items: ref('CompactMemoryResult') },
    },
  },

  SearchFilters: {
    type: 'object',
    description: 'Optional post-filters applied after mem0 recall.',
    additionalProperties: false,
    properties: {
      project: { type: 'string', description: 'Keep only results whose metadata.project matches' },
      type: { type: 'string', description: 'Keep only results whose metadata.type matches' },
    },
  },

  SearchRequest: {
    type: 'object',
    required: ['query'],
    additionalProperties: false,
    properties: {
      query: { type: 'string', description: 'Semantic search query (non-empty)' },
      limit: {
        type: 'integer',
        minimum: 1,
        maximum: 100,
        default: 5,
        description: 'Max results. Clamped to [1, 100]; default 5.',
      },
      include_superseded: {
        type: 'boolean',
        default: false,
        description:
          'If true, return results regardless of status/invalidated_at. Default false (exclude superseded/deprecated/rejected and anything with invalidated_at).',
      },
      only_superseded: {
        type: 'boolean',
        default: false,
        description:
          'Opt-in superseded-only listing. Inverts the status filter — returns ONLY status=superseded records. Mode (a): with filters.lane/persona → restrict to that partition. Mode (b): no filters → all superseded across partitions, each row exposing lane/persona/supersededBy. Wins over include_superseded when both set. Default limit 50 when no explicit limit given.',
      },
      offset: {
        type: 'integer',
        minimum: 0,
        default: 0,
        description: 'Pagination offset for only_superseded listing (0-based). Ignored when only_superseded is false/absent.',
      },
      filters: ref('SearchFilters'),
    },
  },

  SearchResponse: {
    type: 'object',
    description:
      'Default response shape for /api/search: `{results: [CompactMemoryResult]}`. Add ?full=1 to get the full FullSearchResult shape in each result instead.',
    required: ['results'],
    properties: {
      results: { type: 'array', items: ref('CompactMemoryResult') },
    },
  },

  SearchResponseFull: {
    type: 'object',
    description: 'Full response shape for /api/search when ?full=1 is provided.',
    required: ['results'],
    properties: {
      results: { type: 'array', items: ref('FullSearchResult') },
    },
  },

  ListResponseFull: {
    type: 'object',
    description: 'Full response shape for /api/list when ?full=1 is provided: raw mem0 items.',
    required: ['results'],
    properties: {
      results: { type: 'array', items: ref('MemoryResult') },
    },
  },

  RecentResponseFull: {
    type: 'object',
    description: 'Full response shape for /api/recent/{project} when ?full=1 is provided.',
    required: ['results'],
    properties: {
      results: { type: 'array', items: ref('RecentFullResult') },
    },
  },

  AddRequest: {
    type: 'object',
    required: ['text'],
    additionalProperties: false,
    properties: {
      text: { type: 'string', description: 'Raw text to extract facts from and store.' },
      metadata: ref('MemoryMetadata'),
    },
  },

  AddResponse: {
    type: 'object',
    description:
      'Raw mem0 add() return shape. `results` is the list of extracted/upserted atomic facts.',
    properties: {
      results: {
        type: 'array',
        items: {
          type: 'object',
          additionalProperties: true,
          properties: {
            id: { type: 'string' },
            memory: { type: 'string' },
            event: { type: 'string', description: 'ADD | DEDUP_MERGED | SUPERSEDED_INBAND | IDENTITY_UPSERT (an abstained extraction returns an empty results array, not an event)' },
          },
        },
      },
    },
  },

  ReindexRequest: {
    type: 'object',
    required: ['path'],
    additionalProperties: false,
    properties: {
      path: {
        type: 'string',
        description:
          'Vault-relative path to the markdown file to (re)index. Traversal outside the vault is rejected. state.md is never reindexed.',
      },
    },
  },

  ReindexResponse: {
    type: 'object',
    required: ['ok', 'path', 'id', 'indexed'],
    properties: {
      ok: { type: 'boolean', enum: [true] },
      path: { type: 'string' },
      id: { type: 'string', description: 'metadata.id that was indexed' },
      indexed: { type: 'boolean', enum: [true] },
    },
  },

  StateResponse: {
    type: 'object',
    required: ['ok', 'project'],
    properties: {
      ok: { type: 'boolean', enum: [true] },
      project: { type: 'string' },
      state: {
        oneOf: [
          {
            type: 'object',
            required: ['frontmatter', 'body'],
            properties: {
              frontmatter: { type: 'object', additionalProperties: true },
              body: { type: 'string' },
            },
          },
          { type: 'null' },
        ],
      },
      valid_from: {
        oneOf: [
          { type: 'string', format: 'date-time' },
          { type: 'null' },
        ],
        description:
          'The state document\'s server-stamped merge instant (frontmatter valid_from), null when no document exists. Not a supersession input.',
      },
    },
  },

  ReactionRequest: {
    type: 'object',
    required: ['run_id', 'message_id', 'message_ts', 'reaction_count'],
    additionalProperties: false,
    properties: {
      run_id: {
        type: 'string',
        maxLength: 256,
        description: 'Opaque channel/session key exactly as the capture surface sent it (e.g. an OpenClaw sessionKey). Matched by equality; never parsed.',
      },
      message_id: {
        type: 'string',
        maxLength: 128,
        description: 'Opaque platform message id of the reacted message.',
      },
      message_ts: {
        type: 'string',
        format: 'date-time',
        description: 'Platform timestamp of the reacted message (ISO 8601). Old timestamps are valid; a timestamp in the future beyond the server skew allowance yields outcome=unaddressed with reason=ts_future (retry — it self-heals after clock sync).',
      },
      message_hash: {
        type: 'string',
        maxLength: 64,
        description: 'Optional md5 hex of the message content — a best-effort resolution refiner, never load-bearing.',
      },
      reaction_count: {
        type: 'integer',
        minimum: 0,
        description: 'ABSOLUTE current reaction count on the message (not a delta). 0 = full removal. Repeats are idempotent.',
      },
      reaction_types: {
        type: 'array',
        items: { type: 'string', maxLength: 64 },
        maxItems: 16,
        description: 'Reaction type labels (e.g. emoji). Trimmed to bounds server-side.',
      },
    },
  },

  ReactionResponse: {
    type: 'object',
    required: ['ok', 'outcome', 'point_ids', 'annotated', 'failed'],
    properties: {
      ok: { type: 'boolean', enum: [true] },
      outcome: {
        type: 'string',
        enum: ['stored', 'abstained', 'unaddressed'],
        description: "The resolved capture's admission verdict ('stored'/'abstained'), or 'unaddressed' when no capture matched.",
      },
      reason: {
        type: 'string',
        enum: ['ts_future', 'no_capture', 'no_surviving_point'],
        description: 'Present only for unaddressed outcomes: ts_future (clock ahead of server — retry), no_capture (no ledger row matched — retry with backoff; the capture may not have landed yet), no_surviving_point (resolved, but every recorded point is gone).',
      },
      point_ids: {
        type: 'array',
        items: { type: 'string' },
        description: 'Terminal point ids the reaction was attached to (after dedup/supersession resolution).',
      },
      annotated: { type: 'integer', minimum: 0, description: 'Points whose payload annotation succeeded this call.' },
      failed: { type: 'integer', minimum: 0, description: 'Points whose payload annotation failed this call (self-heals on a later call).' },
    },
  },

  AppendTurnRequest: {
    type: 'object',
    required: ['project', 'content', 'role'],
    additionalProperties: false,
    properties: {
      project: {
        type: 'string',
        pattern: SLUG,
        description: `Project slug. Must match ${SLUG}.`,
      },
      content: {
        type: 'string',
        maxLength: 8192,
        description: 'Turn content (max 8 192 chars).',
      },
      role: {
        type: 'string',
        enum: ['user', 'assistant', 'system'],
        description: 'Speaker role.',
      },
      timestamp: {
        type: 'string',
        format: 'date-time',
        description: 'ISO 8601 timestamp. Defaults to server clock when omitted.',
      },
      conversation_id: {
        type: 'string',
        description: 'Optional conversation identifier stored in the turn header.',
      },
    },
  },

  AppendTurnResponse: {
    type: 'object',
    required: ['schema_version', 'ok', 'path', 'appended', 'bytes_written'],
    properties: {
      schema_version: { type: 'integer', enum: [1] },
      ok: { type: 'boolean', enum: [true] },
      path: { type: 'string', description: 'Vault-relative path written, e.g. captures/<project>/raw/<date>.md' },
      appended: { type: 'boolean', enum: [true] },
      bytes_written: { type: 'integer', minimum: 0, description: 'Bytes appended to the file' },
    },
  },

  CheckpointRequest: {
    type: 'object',
    additionalProperties: false,
    properties: {
      project: {
        type: 'string',
        pattern: SLUG,
        description: `Project slug to checkpoint. Must match ${SLUG}.`,
      },
      since: {
        type: 'string',
        format: 'date-time',
        description: 'ISO 8601 start of capture window (inclusive). Defaults to all captures.',
      },
      until: {
        type: 'string',
        format: 'date-time',
        description: 'ISO 8601 end of capture window (inclusive). Defaults to now.',
      },
      skip_state_merge: {
        type: 'boolean',
        default: false,
        description: 'When true, produce a summary but skip the state.md merge step.',
      },
      // #309. STRIPPED from the Custom GPT mirror in
      // generateCustomGPTActionsSpec() — see the note there. Opt-in only:
      // omitting `mode` keeps the synchronous 200 behaviour byte-for-byte, and
      // any value other than "accepted" is a 400 rather than a silent fallback.
      mode: {
        type: 'string',
        enum: ['accepted'],
        description: 'Set to "accepted" to return 202 as soon as the request validates and run synthesis in the background. The response body is EMPTY — no summary_id, no job id, and no outcome. Intended for hooks whose host may reap them before synthesis finishes (#309). A failed background job is reported server-side via the signal.checkpoint_failure counter, never to this caller. Omit for the synchronous 200 behaviour. Any other value is rejected with 400.',
      },
    },
  },

  CheckpointResponse: {
    description: 'Result of a successful checkpoint (ok:true), a thin-transcript abstention (ok:true, skipped), or soft failure (ok:false).',
    oneOf: [
      {
        type: 'object',
        title: 'CheckpointAbstained',
        description: '#185 thin-transcript abstention: the assembled transcript fell below both admission floors (bytes AND turns), so no summary was generated and nothing was written. Raw captures remain on disk and roll into the next checkpoint.',
        required: ['schema_version', 'ok', 'skipped', 'transcript_bytes', 'transcript_turns', 'duration_ms'],
        properties: {
          schema_version: { type: 'integer', enum: [1] },
          ok: { type: 'boolean', enum: [true] },
          skipped: { type: 'string', enum: ['thin_transcript'] },
          transcript_bytes: { type: 'integer', minimum: 0, description: 'Byte length of the trimmed assembled transcript' },
          transcript_turns: { type: 'integer', minimum: 0, description: 'Count of append-turn headers found in the transcript' },
          duration_ms: { type: 'integer', minimum: 0, description: 'Wall-clock duration in milliseconds' },
        },
      },
      {
        type: 'object',
        title: 'CheckpointSuccess',
        description: 'Chunked-checkpoint result (spec §4.6). One run digests at most max_chunks_per_run chunks of the pending backlog; backlog_remaining:true means the cursor has more to digest — repeat the call (or the next session-end) to continue draining.',
        required: ['schema_version', 'ok', 'summary_id', 'summary_path', 'state_updated', 'cost_usd', 'tokens_in', 'tokens_out', 'duration_ms', 'chunks_done', 'backlog_remaining'],
        properties: {
          schema_version: { type: 'integer', enum: [1] },
          ok: { type: 'boolean', enum: [true] },
          summary_id: {
            oneOf: [{ type: 'string' }, { type: 'null' }],
            description: "Filename stem of the last committed chunk's session summary this run. Null when zero chunks committed (e.g. the run stopped on raw_lock or cost_cap before any chunk committed).",
          },
          summary_path: {
            oneOf: [{ type: 'string' }, { type: 'null' }],
            description: "Vault-relative path of the last committed chunk's session summary this run. Null when zero chunks committed.",
          },
          state_updated: { type: 'boolean', description: 'Whether state.md was updated' },
          state_path: {
            oneOf: [{ type: 'string' }, { type: 'null' }],
            description: 'Vault-relative path of state.md, or null when skip_state_merge=true',
          },
          cost_usd: { type: 'number', description: 'Total LLM cost in USD, summed across every chunk committed this run' },
          tokens_in: { type: 'integer', description: 'Total input tokens consumed, summed across every chunk committed this run' },
          tokens_out: { type: 'integer', description: 'Total output tokens produced, summed across every chunk committed this run' },
          duration_ms: { type: 'integer', minimum: 0, description: 'Wall-clock duration in milliseconds' },
          chunks_done: { type: 'integer', minimum: 0, description: 'Count of chunks durably committed this run.' },
          backlog_remaining: {
            type: 'boolean',
            description: 'True when pending backlog remains after this run — repeat the call (or the next session-end) to keep draining; false when the digest is caught up.',
          },
          thin_tail: {
            type: 'boolean',
            enum: [true],
            description: 'True only when a thin end-of-corpus tail followed at least one committed chunk this run. The tail itself was not summarized; it digests once more content arrives.',
          },
          stopped: {
            type: 'object',
            description: 'Present when the run stopped before exhausting the backlog for a reason other than a caught-up finish. Open enum — new reason values are additive.',
            required: ['reason'],
            properties: {
              reason: {
                type: 'string',
                description: 'Why the run stopped short. Documented: raw_lock (next raw file locked by another writer), cost_cap (daily cost cap hit mid-run), provider_ratelimit / provider_failure (summarizer failed after >=1 chunk committed), chunk_cap (max_chunks_per_run reached, backlog remains). Open enum — additive.',
              },
            },
          },
          truncated: {
            type: 'boolean',
            enum: [true],
            deprecated: true,
            description: 'Deprecated alias of backlog_remaining (or, in windowed since/until mode, the legacy 1MB transcript-assembly cap). Removal tracked in #247 — read backlog_remaining instead.',
          },
        },
      },
      {
        type: 'object',
        title: 'CheckpointFailure',
        description: 'v0.6 §5.1 unified envelope — see ErrorResponse schema. Stable codes for /api/checkpoint failures: UPSTREAM_FAILURE (502), STATE_LOCK_CONTENTION (503), INPUT_INVALID (400).',
        required: ['ok', 'error'],
        properties: {
          ok: { type: 'boolean', enum: [false] },
          error: {
            type: 'object',
            properties: {
              code: { type: 'string', pattern: '^(AUTH|INPUT|STATE|LIMIT|UPSTREAM|SERVER)_' },
              message: { type: 'string' },
              retryable: { type: 'boolean' },
              stage: {
                type: 'string',
                description: 'Which pipeline stage failed. Open enum — documented: summarize (0-chunk summarizer failure), reindex (post-commit reindex exhausted retries), cursor_write (cursor persist failed, e.g. ENOSPC). Additive.',
              },
              provider_class: {
                type: 'string',
                description: 'Summarizer failure class, present alongside stage:"summarize". Open enum — documented: ratelimit, config, upstream. Additive.',
              },
              summary_id: {
                type: 'string',
                description: 'Filename stem of the durably-written summary whose reindex failed. Present alongside stage:"reindex" — the doc committed but its index write did not.',
              },
              summary_path: {
                type: 'string',
                description: 'Vault-relative path of the durably-written summary whose reindex failed. Present alongside stage:"reindex"; retry via a per-doc /api/reindex.',
              },
            },
            required: ['code', 'message', 'retryable'],
          },
        },
      },
    ],
  },

  DeleteRequest: {
    description:
      'Two shapes: A) `{ metadata: { id } }` to delete every mem0 entry whose metadata.id matches; B) `{ id }` to delete a single entry by mem0 UUID.',
    oneOf: [
      {
        type: 'object',
        title: 'DeleteByMetadataId',
        required: ['metadata'],
        additionalProperties: false,
        properties: {
          metadata: {
            type: 'object',
            required: ['id'],
            properties: { id: { type: 'string', minLength: 1 } },
          },
        },
      },
      {
        type: 'object',
        title: 'DeleteByUuid',
        required: ['id'],
        additionalProperties: false,
        properties: {
          id: { type: 'string', minLength: 1, description: 'mem0 UUID' },
        },
      },
    ],
  },

  DeleteResponse: {
    type: 'object',
    required: ['ok', 'deleted', 'query'],
    properties: {
      ok: { type: 'boolean', enum: [true] },
      deleted: { type: 'integer', minimum: 0, description: 'Count of entries actually removed' },
      query: { type: 'string', description: 'Echo of the delete criterion, e.g. metadata.id=foo' },
    },
  },

  DeleteByUuidResponse: {
    type: 'object',
    required: ['deleted'],
    properties: {
      deleted: { type: 'string', description: 'The mem0 UUID that was deleted' },
    },
  },

  HealthResponse: {
    type: 'object',
    required: ['ok', 'memories'],
    properties: {
      ok: { type: 'boolean', enum: [true] },
      memories: { type: 'integer', minimum: 0, description: 'Count of memories for MEM0_USER_ID' },
    },
  },

  // ── MCP (JSON-RPC 2.0) ────────────────────────────────────────────────────

  JsonRpcRequest: {
    type: 'object',
    required: ['jsonrpc', 'method'],
    properties: {
      jsonrpc: { type: 'string', enum: ['2.0'] },
      id: {
        oneOf: [{ type: 'string' }, { type: 'number' }, { type: 'null' }],
        description: 'Correlation id. Omit for notifications.',
      },
      method: {
        type: 'string',
        description:
          'MCP method. Supported: initialize, notifications/initialized, tools/list, tools/call.',
      },
      params: { type: 'object', additionalProperties: true },
    },
  },

  JsonRpcResponse: {
    type: 'object',
    description: 'Standard JSON-RPC 2.0 response envelope. Either `result` or `error` is present.',
    required: ['jsonrpc'],
    properties: {
      jsonrpc: { type: 'string', enum: ['2.0'] },
      id: {
        oneOf: [{ type: 'string' }, { type: 'number' }, { type: 'null' }],
      },
      result: { type: 'object', additionalProperties: true },
      error: {
        type: 'object',
        required: ['code', 'message'],
        properties: {
          code: { type: 'integer' },
          message: { type: 'string' },
        },
      },
    },
  },
};

// ---------------------------------------------------------------------------
// Path builders
// ---------------------------------------------------------------------------

function pathHealth() {
  return {
    get: {
      operationId: 'getHealth',
      summary: 'Liveness + memory count',
      description:
        'Returns `{ ok: true, memories: <count> }`. Used by container orchestrators and the MCP plugin auto-start hook.',
      responses: {
        200: {
          description: 'Server is healthy',
          content: {
            'application/json': { schema: ref('HealthResponse') },
          },
        },
        ...RESP_500,
      },
    },
  };
}

function pathSearch() {
  return {
    post: {
      operationId: 'searchMemories',
      summary: 'Semantic search',
      description:
        'Body form. Returns `{results: [...]}` with compact items by default; add `?full=1` to get the full FullSearchResult shape in each result instead. Applies default status filter (excludes superseded/deprecated/rejected, and any doc with invalidated_at set) unless `include_superseded=true`. Optional `filters.project` / `filters.type` are applied after mem0 recall.',
      parameters: [
        {
          name: 'full',
          in: 'query',
          required: false,
          schema: { type: 'boolean', default: false },
          description: 'When true, return the full FullSearchResult shape in each result instead of the compact CompactMemoryResult shape. The outer envelope (`{results: [...]}`) is the same either way.',
        },
      ],
      requestBody: {
        required: true,
        content: {
          'application/json': { schema: ref('SearchRequest') },
        },
      },
      responses: {
        200: {
          description: 'Search succeeded. Response is `{results: [...]}`; items are compact (CompactMemoryResult) by default, or full (FullSearchResult) when ?full=1.',
          content: {
            'application/json': {
              schema: {
                oneOf: [ref('SearchResponse'), ref('SearchResponseFull')],
              },
            },
          },
        },
        400: {
          ...ERROR_RESPONSE,
          description: 'Missing or invalid `query`',
        },
        ...RESP_500,
      },
    },
    get: {
      operationId: 'searchMemoriesByQueryString',
      summary: 'Semantic search (query-string form)',
      description:
        'Mirror of POST /api/search. Accepts `q`, `limit`, `include_superseded`, `type`, `full` via query string. The query-string form does not support `filters.project`; use POST for that.',
      parameters: [
        {
          name: 'q',
          in: 'query',
          required: true,
          schema: { type: 'string', minLength: 1 },
          description: 'Semantic search query',
        },
        {
          name: 'limit',
          in: 'query',
          required: false,
          schema: { type: 'integer', minimum: 1, maximum: 100, default: 5 },
        },
        {
          name: 'include_superseded',
          in: 'query',
          required: false,
          schema: { type: 'boolean', default: false },
        },
        {
          name: 'only_superseded',
          in: 'query',
          required: false,
          schema: { type: 'boolean', default: false },
          description: 'Opt-in superseded-only listing — returns ONLY status=superseded records. Mode (b) only (no lane/persona scope; use POST for mode (a)). Default limit 50 when no explicit limit given. Wins over include_superseded.',
        },
        {
          name: 'offset',
          in: 'query',
          required: false,
          schema: { type: 'integer', minimum: 0, default: 0 },
          description: 'Pagination offset for only_superseded listing (0-based). Ignored when only_superseded is false/absent.',
        },
        {
          name: 'type',
          in: 'query',
          required: false,
          schema: { type: 'string' },
          description: 'Post-filter by metadata.type',
        },
        {
          name: 'full',
          in: 'query',
          required: false,
          schema: { type: 'boolean', default: false },
          description: 'When true, return the full FullSearchResult shape in each result instead of the compact CompactMemoryResult shape. The outer envelope (`{results: [...]}`) is the same either way.',
        },
      ],
      responses: {
        200: {
          description: 'Search succeeded. Response is `{results: [...]}`; items are compact (CompactMemoryResult) by default, or full (FullSearchResult) when ?full=1.',
          content: {
            'application/json': {
              schema: {
                oneOf: [ref('SearchResponse'), ref('SearchResponseFull')],
              },
            },
          },
        },
        400: {
          ...ERROR_RESPONSE,
          description: 'Missing `q`',
        },
        ...RESP_500,
      },
    },
  };
}

function pathAdd() {
  return {
    post: {
      operationId: 'addMemory',
      summary: 'Extract facts and store via mem0',
      description:
        'Passes `text` through mem0\'s LLM fact extractor and persists the resulting atomic memories. Optional `metadata` is attached to every extracted fact.',
      requestBody: {
        required: true,
        content: {
          'application/json': { schema: ref('AddRequest') },
        },
      },
      responses: {
        200: {
          description: 'Facts extracted and stored',
          content: { 'application/json': { schema: ref('AddResponse') } },
        },
        ...RESP_500,
      },
    },
  };
}

function pathList() {
  return {
    get: {
      operationId: 'listMemories',
      summary: 'List all memories for MEM0_USER_ID',
      description:
        'Returns the unfiltered list of every memory for the server\'s configured user. Response is `{results: [...]}` with compact items by default; add `?full=1` to get the full MemoryResult shape in each result instead.',
      parameters: [
        {
          name: 'full',
          in: 'query',
          required: false,
          schema: { type: 'boolean', default: false },
          description: 'When true, return the full MemoryResult shape in each result instead of the compact CompactMemoryResult shape. The outer envelope (`{results: [...]}`) is the same either way.',
        },
      ],
      responses: {
        200: {
          description:
            'Memory list. Always wrapped in `{ results: [...] }` envelope per spec §4.1 (v0.6 breaking change — unified with /api/search and /api/recent). Default: compact CompactMemoryResult items; with ?full=1: full MemoryResult items.',
          content: {
            'application/json': {
              schema: {
                oneOf: [
                  ref('CompactSearchResponse'),
                  ref('ListResponseFull'),
                ],
              },
            },
          },
        },
        ...RESP_500,
      },
    },
  };
}

function pathReindex() {
  return {
    post: {
      operationId: 'reindexVaultFile',
      summary: '(Re)index a vault markdown file',
      description:
        'Reads `$VAULT/<path>`, parses frontmatter, deletes prior mem0 entries with matching metadata.id, and re-adds the document with `infer: false`. state.md files are rejected. Filename stem must match frontmatter.id.',
      requestBody: {
        required: true,
        content: {
          'application/json': { schema: ref('ReindexRequest') },
        },
      },
      responses: {
        200: {
          description: 'File indexed',
          content: { 'application/json': { schema: ref('ReindexResponse') } },
        },
        400: {
          ...ERROR_RESPONSE,
          description:
            'Invalid JSON body, missing `path`, path traversal detected, missing required frontmatter fields, id/filename mismatch, or state.md reindex attempt',
        },
        404: {
          ...ERROR_RESPONSE,
          description: 'File not found in vault',
        },
        ...RESP_500,
      },
    },
  };
}

function pathState() {
  return {
    get: {
      operationId: 'getStateByProject',
      summary: 'Read state.md for a project',
      description:
        'Direct vault read of `$VAULT/state/<project>/state.md`. Does NOT hit mem0. When the file does not exist, returns `{ ok: true, project, state: null, valid_from: null }` with status 200 (not 404).',
      parameters: [
        {
          name: 'project',
          in: 'path',
          required: true,
          schema: { type: 'string', pattern: SLUG },
          description: `Project slug. Must match ${SLUG}.`,
        },
      ],
      responses: {
        200: {
          description:
            'State file contents (or `state: null` when the file does not exist for this project)',
          content: { 'application/json': { schema: ref('StateResponse') } },
        },
        400: {
          ...ERROR_RESPONSE,
          description: 'Invalid project name',
        },
        ...RESP_500,
      },
    },
  };
}

function pathRecent() {
  return {
    get: {
      operationId: 'getRecentByProject',
      summary: 'Most-recent memories for a project',
      description:
        'Returns the N most-recently indexed memories for the given project slug. Response is `{results: [...]}` with compact items by default; add `?full=1` to get the full RecentFullResult shape in each result instead. Results are sorted newest-first by updated_at.',
      parameters: [
        {
          name: 'project',
          in: 'path',
          required: true,
          schema: { type: 'string', pattern: SLUG },
          description: `Project slug. Must match ${SLUG}.`,
        },
        {
          name: 'limit',
          in: 'query',
          required: false,
          schema: { type: 'integer', minimum: 1, maximum: 100, default: 10 },
          description: 'Max results to return. Clamped to [1, 100]; default 10.',
        },
        {
          name: 'full',
          in: 'query',
          required: false,
          schema: { type: 'boolean', default: false },
          description: 'When true, return the full RecentFullResult shape in each result instead of the compact CompactMemoryResult shape. The outer envelope (`{results: [...]}`) is the same either way.',
        },
      ],
      responses: {
        200: {
          description: 'Recent memories. Response is `{results: [...]}`; items are compact (CompactMemoryResult) by default, or full (RecentFullResult) when ?full=1.',
          content: {
            'application/json': {
              schema: {
                oneOf: [ref('CompactSearchResponse'), ref('RecentResponseFull')],
              },
            },
          },
        },
        400: {
          ...ERROR_RESPONSE,
          description: 'Invalid project name',
        },
        ...RESP_500,
      },
    },
  };
}

function pathReaction() {
  return {
    post: {
      operationId: 'attachReaction',
      summary: 'Attach a late-arriving platform reaction to the memory its exchange produced',
      description:
        'Producer endpoint (#201): a reaction that lands minutes/hours after capture is resolved '
        + 'against the capture ledger (channel key + timestamp, optional content-hash refiner) and '
        + 'annotates the surviving qdrant point(s) with reaction_count/reaction_types. '
        + 'RETRY CONTRACT: requests are idempotent (absolute counts) — retry on any 5xx AND on '
        + 'outcome=unaddressed, with capped backoff (~10 min); a reaction can land seconds before '
        + 'its capture is recorded. Machine-to-machine only (bearer auth); no MCP tool twin exists '
        + 'by design.',
      requestBody: {
        required: true,
        content: {
          'application/json': { schema: ref('ReactionRequest') },
        },
      },
      responses: {
        200: {
          description: 'Reaction resolved (or cleanly unaddressed — see outcome/reason)',
          content: { 'application/json': { schema: ref('ReactionResponse') } },
        },
        400: {
          ...ERROR_RESPONSE,
          description: 'Malformed input (bad field shapes, per-capture message cap exceeded). Not retryable.',
        },
        502: {
          ...ERROR_RESPONSE,
          description: 'Ledger or point-store failure; the request is safe to retry (idempotent).',
        },
        ...RESP_500,
      },
    },
  };
}

function pathAppendTurn() {
  return {
    post: {
      operationId: 'appendTurn',
      summary: 'Append a raw conversation turn to a project',
      description:
        'Writes a single turn (user/assistant/system) to captures/<project>/raw/<date>.md. Requires UM_MCP_WRITE_ENABLED=true. Parity with MCP tool memory_append_turn; feeds the session-summary pipeline on next checkpoint.',
      requestBody: {
        required: true,
        content: {
          'application/json': { schema: ref('AppendTurnRequest') },
        },
      },
      responses: {
        200: {
          description: 'Turn appended',
          content: { 'application/json': { schema: ref('AppendTurnResponse') } },
        },
        400: {
          ...ERROR_RESPONSE,
          description: 'Invalid request (bad slug, missing role, content too large)',
        },
        403: {
          ...ERROR_RESPONSE,
          description: 'Writes disabled (UM_MCP_WRITE_ENABLED not set)',
        },
        ...RESP_500,
      },
    },
  };
}

function pathCheckpoint() {
  return {
    post: {
      operationId: 'triggerCheckpoint',
      summary: 'Force a session checkpoint (summary + state update)',
      description:
        'Triggers a server-side checkpoint for the given project: reads capture logs, generates a session summary via LLM, and merges it into state.md. Requires UM_MCP_WRITE_ENABLED=true. Parity with MCP tool memory_checkpoint.',
      requestBody: {
        required: true,
        content: {
          'application/json': { schema: ref('CheckpointRequest') },
        },
      },
      responses: {
        200: {
          description: 'Checkpoint completed successfully',
          content: { 'application/json': { schema: ref('CheckpointResponse') } },
        },
        // #309 accepted mode. Declared with NO content at all, which is the
        // contract, not an omission: the response is `writeHead(202); end()`
        // with an empty body and NO Content-Type. An empty body under
        // application/json is not a JSON document — that exact shape broke
        // Codex CLI's rmcp client and is why POST /mcp grew its own 202 path.
        202: {
          description: 'Accepted (mode:"accepted" only): the request validated and synthesis was started in the background. EMPTY body, no Content-Type. Acceptance is NOT completion — the checkpoint may still fail afterwards, and this caller will never hear about it.',
        },
        400: {
          ...ERROR_RESPONSE,
          description: 'Soft checkpoint failure (e.g. cost cap hit, invalid project, checkpoint in progress)',
        },
        403: {
          ...ERROR_RESPONSE,
          description: 'Writes disabled (UM_MCP_WRITE_ENABLED not set)',
        },
        // Task 8: these two codes are live behavior today (mem0-mcp-http.mjs's
        // handleCheckpointRequest, spec §8's pinned-behavior table) but were
        // never declared here — a pre-existing doc/reality gap. See
        // CheckpointFailure for the shared error-object shape.
        502: {
          ...ERROR_RESPONSE,
          description: 'Upstream failure (UPSTREAM_FAILURE): summarizer failed with zero chunks committed this run, or a post-commit reindex exhausted its retries. `stage`/`provider_class` on the error object disambiguate; a reindex failure also carries `summary_id`/`summary_path` for the drain\'s per-doc retry.',
        },
        503: {
          ...ERROR_RESPONSE,
          description: 'State lock contention (STATE_LOCK_CONTENTION): a concurrent checkpoint already holds this project\'s state.md lock during the two-phase summary write. Safe to retry.',
        },
        ...RESP_500,
      },
    },
  };
}

function pathDelete() {
  return {
    post: {
      operationId: 'deleteMemory',
      summary: 'Delete by metadata.id or mem0 UUID',
      description:
        'Two shapes — send exactly one of: `{ metadata: { id } }` to delete every entry matching metadata.id, or `{ id }` to delete one entry by mem0 UUID. Missing or both-present produces 400.',
      requestBody: {
        required: true,
        content: {
          'application/json': { schema: ref('DeleteRequest') },
        },
      },
      responses: {
        200: {
          description: 'Delete completed (may have deleted 0 entries)',
          content: { 'application/json': { schema: ref('DeleteResponse') } },
        },
        400: {
          ...ERROR_RESPONSE,
          description: 'Invalid JSON, both shapes provided, or missing id',
        },
        ...RESP_500,
      },
    },
  };
}

function pathDeleteById() {
  return {
    delete: {
      operationId: 'deleteMemoryByUuid',
      summary: 'Delete a memory by mem0 UUID (URL parameter form)',
      description:
        'Alternative to POST /api/delete with `{ id }`. The `:id` URL segment is forwarded directly to mem0. Errors from mem0 (e.g. unknown UUID) surface as 500.',
      parameters: [
        {
          name: 'id',
          in: 'path',
          required: true,
          schema: { type: 'string', minLength: 1 },
          description: 'mem0 UUID',
        },
      ],
      responses: {
        200: {
          description: 'Entry deleted',
          content: { 'application/json': { schema: ref('DeleteByUuidResponse') } },
        },
        ...RESP_500,
      },
    },
  };
}

function pathMcp() {
  return {
    post: {
      operationId: 'mcpJsonRpc',
      summary: 'MCP (JSON-RPC 2.0) endpoint',
      description:
        'Accepts MCP protocol messages: `initialize`, `notifications/initialized`, `tools/list`, `tools/call`. A notification (any JSON-RPC message with no `id`) is acknowledged with HTTP 202 Accepted and no body, per the MCP streamable-HTTP transport. See docs/mcp-tools.md for the tool catalog.',
      requestBody: {
        required: true,
        content: {
          'application/json': { schema: ref('JsonRpcRequest') },
        },
      },
      responses: {
        200: {
          description: 'JSON-RPC response to a request (a message carrying an `id`)',
          content: {
            'application/json': { schema: ref('JsonRpcResponse') },
          },
        },
        202: {
          description:
            'Notification accepted (a message with no `id`, e.g. `notifications/initialized`). No body, no Content-Type.',
        },
        ...RESP_500,
      },
    },
  };
}

function pathOpenapi() {
  return {
    get: {
      operationId: 'getOpenApiSpec',
      summary: 'This spec — self-describing',
      description:
        'Returns this OpenAPI 3.1 document as YAML. Consumed by ChatGPT Custom GPT Actions (Phase D) and tooling that prefers an authoritative spec URL.',
      responses: {
        200: {
          description: 'OpenAPI 3.1 YAML document',
          content: {
            'application/yaml': {
              schema: { type: 'string', description: 'OpenAPI 3.1 YAML text' },
            },
          },
        },
      },
    },
  };
}

// ---------------------------------------------------------------------------
// Top-level spec
// ---------------------------------------------------------------------------

export function buildSpec() {
  return {
    openapi: '3.1.0',
    info: {
      title: 'universal-memory',
      version: SERVER_VERSION,
      description:
        'HTTP API for universal-memory session continuity layer. Markdown-first vault + vector index via mem0. Exposes REST endpoints under /api/* and an MCP (JSON-RPC 2.0) endpoint at /mcp.',
      license: {
        name: 'MIT',
        url: 'https://github.com/goldenwo/universal-memory/blob/main/LICENSE',
      },
    },
    servers: [
      {
        url: (process.env.UM_PUBLIC_BASE_URL ?? 'http://localhost:6335').replace(/\/+$/, ''),
        description: 'universal-memory server (UM_PUBLIC_BASE_URL or localhost:6335)',
      },
    ],
    tags: [
      { name: 'health', description: 'Liveness and self-description' },
      { name: 'search', description: 'Semantic search + retrieval' },
      { name: 'mutations', description: 'Add / reindex / delete' },
      { name: 'state', description: 'Project state-of-play (vault-direct)' },
      { name: 'mcp', description: 'MCP JSON-RPC protocol endpoint' },
    ],
    paths: {
      '/health': pathHealth(),
      '/openapi.yaml': pathOpenapi(),
      '/api/search': pathSearch(),
      '/api/add': pathAdd(),
      '/api/list': pathList(),
      '/api/reindex': pathReindex(),
      '/api/state/{project}': pathState(),
      '/api/recent/{project}': pathRecent(),
      '/api/append-turn': pathAppendTurn(),
      '/api/reaction': pathReaction(),
      '/api/checkpoint': pathCheckpoint(),
      '/api/delete': pathDelete(),
      '/api/{id}': pathDeleteById(),
      '/mcp': pathMcp(),
    },
    components: {
      schemas: SCHEMAS,
    },
  };
}

/**
 * Generate the full OpenAPI 3.1 spec as a YAML string. Safe to call on every
 * request (~few ms); no IO.
 */
export function generateOpenAPISpec() {
  const spec = buildSpec();
  return YAML.stringify(spec);
}

// ---------------------------------------------------------------------------
// Custom GPT Actions (trimmed) spec — Phase D Task D2
// ---------------------------------------------------------------------------

/**
 * Strip 5xx responses from an operation object in-place. ChatGPT Custom GPT
 * Actions validators flag server-error schemas on several action types; only
 * 2xx and 4xx responses should reach the imported spec.
 */
function strip5xxResponses(operation) {
  if (!operation || !operation.responses) return;
  for (const code of Object.keys(operation.responses)) {
    if (/^5\d\d$/.test(code)) {
      delete operation.responses[code];
    }
  }
}

/**
 * Return a deep-cloned operation with the given `operationId` and all 5xx
 * responses removed. Used to derive Custom-GPT-ready operations from the
 * same per-path builders as the full spec (single source of truth for
 * request/response shapes).
 */
function cloneAndRewriteOperation(operation, operationId) {
  const clone = JSON.parse(JSON.stringify(operation));
  clone.operationId = operationId;
  strip5xxResponses(clone);
  return clone;
}

/**
 * Walk a JSON value and collect every `#/components/schemas/<Name>` reference.
 * Used to prune `components.schemas` down to only what the trimmed paths
 * actually reference (transitively).
 */
function collectRefs(node, acc) {
  if (node == null || typeof node !== 'object') return;
  if (Array.isArray(node)) {
    for (const item of node) collectRefs(item, acc);
    return;
  }
  for (const [k, v] of Object.entries(node)) {
    if (k === '$ref' && typeof v === 'string') {
      const m = v.match(/^#\/components\/schemas\/(.+)$/);
      if (m) acc.add(m[1]);
    } else {
      collectRefs(v, acc);
    }
  }
}

// Curated gpt-subset rewrites (ChatGPT hard limit: 300 chars/description).
// `expect` pins the source text: if the source description is edited, the
// generator throws "drifted" so the curation is consciously re-done — never
// silently stale, never silently truncated.
//
// `at` must equal the walker's breadcrumb minus the leading 'gpt.' prefix —
// the drift test pins this.  Derive empirically: the walker builds childPath as
//   k.includes('/') ? `${path}["${k}"]` : `${path}.${k}`
// so slash-containing segments are double-quoted bracket form and normal keys
// are dot-separated.  The match in capDescriptions() is exact: childPath === 'gpt.' + e.at.
const GPT_DESCRIPTION_OVERRIDES = [
  {
    // must equal the walker's breadcrumb minus the 'gpt.' prefix — the drift test pins this.
    // #319: valid_from's meaning (truth time; the ranking date; the supersession-direction input).
    at: 'components.schemas.MemoryMetadata.properties.valid_from.description',
    expect:
      'Truth time: when the fact or document became true (UTC ISO-8601), distinct from when it was written. The server stamps the write instant when the caller supplies no usable value; a usable caller value wins; an identity ADR write (type adr with adr_id) routes decided_at into it. Temporal ranking reads this field and nothing else. Supersession direction compares it on both sides: the side with the later valid_from is the newer one and only an incoming-newer pair can supersede; a stored side without one abstains, and a value on either side more than 5 minutes past the server clock abstains as future (stored-future / incoming-future). The write timestamp (createdAt) and decided_at are never consulted.',
    text: 'Truth time: when the fact became true (UTC ISO-8601), not the write instant. Server-stamped when absent; a usable caller value wins; ADR writes route decided_at into it. Ranking reads only this field. Supersession compares both sides; only incoming-newer acts; missing or >5 min future abstain.',
  },
  {
    // must equal the walker's breadcrumb minus the 'gpt.' prefix — the drift test pins this.
    at: 'paths["/api/search"].post.description',
    expect:
      'Body form. Returns `{results: [...]}` with compact items by default; add `?full=1` to get the full FullSearchResult shape in each result instead. Applies default status filter (excludes superseded/deprecated/rejected, and any doc with invalidated_at set) unless `include_superseded=true`. Optional `filters.project` / `filters.type` are applied after mem0 recall.',
    text: 'POST body. Returns {results:[...]} compact by default; ?full=1 for full shape. Excludes superseded/deprecated/rejected and invalidated docs unless include_superseded=true. Optional filters.project/filters.type applied after recall.',
  },
  {
    // must equal the walker's breadcrumb minus the 'gpt.' prefix — the drift test pins this.
    at: 'components.schemas.SearchRequest.properties.only_superseded.description',
    expect:
      'Opt-in superseded-only listing. Inverts the status filter — returns ONLY status=superseded records. Mode (a): with filters.lane/persona → restrict to that partition. Mode (b): no filters → all superseded across partitions, each row exposing lane/persona/supersededBy. Wins over include_superseded when both set. Default limit 50 when no explicit limit given.',
    text: 'Superseded-only listing: returns ONLY status=superseded records. Mode (a): with filters.lane/persona → restrict partition. Mode (b): no filters → all superseded across partitions. Wins over include_superseded when both set. Default limit 50.',
  },
  {
    // must equal the walker's breadcrumb minus the 'gpt.' prefix — the drift test pins this.
    at: 'components.schemas.CompactMemoryResult.properties.score.description',
    expect:
      'Optional relevance score (present on search results; absent on list/recent). When UM_TEMPORAL_DECAY=true this is the decayed score — undated results take an imputed factor (relative to the dated cohort\'s age at the policy quantile when the corpus statistic is available, else exp(-0.25)) rather than being left unscaled; when UM_TEMPORAL_QUERY=true and a date expression resolves, it is the window-re-ranked score instead; with decay also enabled, undated results inside the window take the same imputed factor as under decay.',
    text: 'Relevance score (search results only). With UM_TEMPORAL_DECAY=true this is the decayed score; undated results take an imputed factor, corpus-relative when available, else exp(-0.25). With UM_TEMPORAL_QUERY=true a resolved date window re-ranks instead; both on, undated take the same factor.',
  },
  {
    // must equal the walker's breadcrumb minus the 'gpt.' prefix — the drift test pins this.
    at: 'components.schemas.MemoryResult.properties.score.description',
    expect:
      'Relevance score. When UM_TEMPORAL_DECAY=true this is the decayed score: a result with a resolvable event time is scaled by exp(-age/halfLife), and a result WITHOUT one is scaled by an imputed factor — relative to the dated cohort\'s age at the policy quantile when the corpus statistic is available, else exp(-0.25) — rather than left unscaled. When UM_TEMPORAL_QUERY=true and the query resolves a date expression, the window re-rank applies INSTEAD of decay and out-of-window results carry a demotion factor; with decay also enabled, undated results inside the window take the same imputed factor as under decay.',
    text: 'Relevance score. With UM_TEMPORAL_DECAY=true this is the decayed score: dated results scale by exp(-age/halfLife), undated ones by an imputed factor (corpus-relative, else exp(-0.25)). With UM_TEMPORAL_QUERY=true a resolved date window re-ranks instead; both on, undated take the same factor.',
  },
];

const GPT_DESCRIPTION_MAX = 300;

/**
 * Walk a cloned OpenAPI doc and ENFORCE the ChatGPT 300-char description limit.
 * Every description that exceeds the limit and is NOT in GPT_DESCRIPTION_OVERRIDES
 * throws — it must be curated before it can ship.  This function never silently
 * truncates; the error names the offending path so the author knows exactly which
 * description to add to GPT_DESCRIPTION_OVERRIDES.
 *
 * Lookup logic for >300-char descriptions:
 *   - Scan GPT_DESCRIPTION_OVERRIDES for an entry whose `expect` matches the
 *     source string → apply `text` (curated rewrite).
 *   - Entry found at a matching location but `expect` differs → throw "drifted".
 *   - No entry at all → throw "un-curated".
 *
 * @param {unknown} node   - The OpenAPI node to walk (mutated in place for overrides).
 * @param {string}  [path] - Breadcrumb path for error messages (e.g. "gpt.paths['/api/search'].post.description").
 */
export function capDescriptions(node, path = 'gpt') {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) {
    for (let i = 0; i < node.length; i++) capDescriptions(node[i], `${path}[${i}]`);
    return;
  }
  for (const [k, v] of Object.entries(node)) {
    // Build the child breadcrumb: bracket-quote segments containing '/' for
    // unambiguous paths (e.g. paths['/api/search'] vs paths./api/search).
    const childPath = k.includes('/') ? `${path}["${k}"]` : `${path}.${k}`;
    if (k === 'description' && typeof v === 'string') {
      if (v.length <= GPT_DESCRIPTION_MAX) {
        // Under the limit — untouched.
      } else {
        // Find entry whose expect matches.
        const matchByExpect = GPT_DESCRIPTION_OVERRIDES.find((e) => e.expect === v);
        if (matchByExpect) {
          node[k] = matchByExpect.text;
        } else {
          // No exact-expect match. Check if there's a same-`at` entry with a
          // different expect — that means the source was edited; throw "drifted".
          // (The `at` field is for maintenance/error messages; matching by expect
          // alone is the authoritative apply condition.)
          const matchByAt = GPT_DESCRIPTION_OVERRIDES.find((e) =>
            childPath === `gpt.${e.at}`
          );
          if (matchByAt) {
            throw new Error(
              `[openapi] gpt-trim: curated description at ${matchByAt.at} has drifted — source text no longer matches the pinned 'expect'. Update GPT_DESCRIPTION_OVERRIDES (at: "${matchByAt.at}") with the new source text and a new curated rewrite.`
            );
          }
          throw new Error(
            `[openapi] gpt-trim: un-curated description exceeds ChatGPT's 300-char limit (${v.length} chars) at ${childPath} — add a curated rewrite to GPT_DESCRIPTION_OVERRIDES instead of letting it ship truncated`
          );
        }
      }
    } else {
      capDescriptions(v, childPath);
    }
  }
}

/**
 * Generate the trimmed OpenAPI 3.1 spec for ChatGPT Custom GPT Actions.
 * Only the 5 routes the GPT needs (search/state/add/delete/recent), operationIds
 * renamed to the MCP-tool-style names ChatGPT surfaces to the model, all
 * 5xx responses stripped, and `components.schemas` pruned to only those
 * schemas still referenced by the kept paths.
 *
 * Output is YAML text. Served from GET /openapi.yaml?gpt=1 and also shipped
 * as the static file plugins/chatgpt-custom-gpt/universal-memory/actions-trimmed.yaml.
 */
export function generateCustomGPTActionsSpec() {
  // Re-use the per-path builders rather than going through buildSpec() so
  // we don't widen the internal-export surface area just for this.
  const searchPath = pathSearch();
  const statePath = pathState();
  const addPath = pathAdd();
  const deletePath = pathDelete();
  const recentPath = pathRecent();
  const appendTurnPath = pathAppendTurn();
  const checkpointPath = pathCheckpoint();

  // POST /api/search only (drop GET; POST has richer filter support)
  const trimmedSearch = {
    post: cloneAndRewriteOperation(searchPath.post, 'memory_search'),
  };
  // GET /api/state/{project}
  const trimmedState = {
    get: cloneAndRewriteOperation(statePath.get, 'memory_state'),
  };
  // POST /api/add
  const trimmedAdd = {
    post: cloneAndRewriteOperation(addPath.post, 'memory_add'),
  };
  // POST /api/delete
  const trimmedDelete = {
    post: cloneAndRewriteOperation(deletePath.post, 'memory_delete'),
  };
  // GET /api/recent/{project}
  const trimmedRecent = {
    get: cloneAndRewriteOperation(recentPath.get, 'memory_recent'),
  };
  // POST /api/append-turn
  const trimmedAppendTurn = {
    post: cloneAndRewriteOperation(appendTurnPath.post, 'memory_append_turn'),
  };
  // POST /api/checkpoint
  const trimmedCheckpoint = {
    post: cloneAndRewriteOperation(checkpointPath.post, 'memory_checkpoint'),
  };

  // Intentionally omitted: /api/list. Custom GPT Actions uses /api/search and
  // /api/recent/{project} for retrieval; a bare "list every memory" action
  // would exceed the GPT's context budget on any non-trivial vault and has no
  // filter/ranking story. /api/list remains in the full spec (/openapi.yaml)
  // for programmatic callers. v0.6 envelope change (spec §4.1) therefore
  // does not need to be mirrored here.
  const paths = {
    '/api/search': trimmedSearch,
    '/api/state/{project}': trimmedState,
    '/api/add': trimmedAdd,
    '/api/delete': trimmedDelete,
    '/api/recent/{project}': trimmedRecent,
    '/api/append-turn': trimmedAppendTurn,
    '/api/checkpoint': trimmedCheckpoint,
  };

  // Prune components.schemas to only those transitively referenced by the
  // trimmed paths. Start from the direct refs in `paths`, then expand
  // through each included schema until the set stops growing.
  const kept = new Set();
  collectRefs(paths, kept);
  let changed = true;
  while (changed) {
    changed = false;
    for (const name of Array.from(kept)) {
      const schema = SCHEMAS[name];
      if (!schema) continue;
      const before = kept.size;
      collectRefs(schema, kept);
      if (kept.size !== before) changed = true;
    }
  }
  // Deep-clone each schema before adding it to the trimmed map. Without this,
  // `trimmedSchemas[name]` would be a live reference to the module-level
  // SCHEMAS object; any mutation below (e.g. the DeleteRequest flatten) would
  // corrupt the shared SCHEMAS for the process lifetime, breaking subsequent
  // calls to generateOpenAPISpec().
  const trimmedSchemas = {};
  for (const name of kept) {
    if (SCHEMAS[name]) trimmedSchemas[name] = structuredClone(SCHEMAS[name]);
  }

  // Re-use info/servers from the full spec but drop tags (the trimmed
  // spec's 5 operations don't need them and several Custom-GPT validators
  // flag unknown tags).
  const full = buildSpec();
  const trimmed = {
    openapi: full.openapi,
    info: {
      ...full.info,
      description:
        'ChatGPT Custom GPT Actions surface for universal-memory. Trimmed subset of the full spec — only the 7 routes a Custom GPT needs (search, state, add, delete, recent, append-turn, checkpoint). Full spec at /openapi.yaml.',
    },
    servers: full.servers,
    paths,
    components: { schemas: trimmedSchemas },
  };

  // Fix 1 (GPT-only): flatten DeleteRequest oneOf → type:object so ChatGPT's
  // validator can parse the body schema. The full spec's oneOf is valid
  // OpenAPI 3.1 — only the GPT path needs flattening.
  //
  // Accepted limitation: the merged object schema does NOT enforce the variants'
  // mutual exclusion (no additionalProperties:false on the merged shape; both
  // `metadata` and `id` keys are accepted simultaneously by ChatGPT's validator).
  // The SERVER still validates for real — it rejects requests that supply both
  // or neither key, returning 400. The GPT spec only needs to be parseable.
  if (trimmed.components.schemas.DeleteRequest) {
    const dr = trimmed.components.schemas.DeleteRequest;
    if (dr.oneOf && !dr.type) {
      // Union the properties of every oneOf variant into a single object schema.
      // Neither variant's properties overlap (metadata vs id), so a simple merge
      // is safe. Shared required fields are intentionally omitted — both variants
      // require exactly one of the two keys, not both at once.
      const mergedProperties = {};
      for (const variant of dr.oneOf) {
        if (variant.properties) {
          Object.assign(mergedProperties, variant.properties);
        }
      }
      delete dr.oneOf;
      dr.type = 'object';
      dr.properties = mergedProperties;
    }
  }

  // Fix 2 (GPT-only): strip #309 accepted mode from the mirror entirely.
  //
  // The spec's "only session-end.sh opts in" has to be ENFORCED here, not
  // merely stated. A Custom GPT is an LLM choosing arguments at runtime: expose
  // `mode` and it will eventually send `mode:"accepted"`, receive an empty 202,
  // and narrate it to the user as a completed checkpoint — when nothing has been
  // written and the real outcome arrives nowhere it can ever see. That is the
  // misreported-success failure the spec's Risks single out, handed to the one
  // caller least able to notice it.
  //
  // The 202 response goes with the flag. Declaring a response whose only
  // trigger has been removed is incoherent, and it would invite exactly the
  // narration above from a model reading the response list.
  //
  // MUST run BEFORE capDescriptions: `mode`'s description is over the 300-char
  // GPT limit, so leaving it in would (correctly) throw there.
  if (trimmed.components.schemas.CheckpointRequest) {
    delete trimmed.components.schemas.CheckpointRequest.properties?.mode;
  }
  delete trimmedCheckpoint.post?.responses?.[202];

  // Fix 3 (GPT-only): cap every description to ≤300 chars (ChatGPT hard limit).
  // Known offenders get curated rewrites via GPT_DESCRIPTION_OVERRIDES; any
  // other over-limit string THROWS (fail-loud — never silently truncated, so
  // the ≤300 walker test stays a real gate).
  capDescriptions(trimmed);

  const yaml = YAML.stringify(trimmed);
  return yaml.endsWith('\n') ? yaml : yaml + '\n';
}
