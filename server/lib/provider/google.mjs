/**
 * server/lib/provider/google.mjs — Google implementation of the Standard Provider Contract.
 *
 * Supports all three surfaces: embeddings (gemini-embedding-2), summarizer
 * (gemini-3.6-flash), and facts (gemini-3.6-flash) — see `defaults` below.
 *
 * Auth: Three-key precedence (Feas-4 from review loop) allows graceful override:
 *   1. UM_GOOGLE_API_KEY (UM-prefixed wins to allow power users to override)
 *   2. GOOGLE_API_KEY (standard Google env var)
 *   3. GEMINI_API_KEY (alternate Google key name)
 *
 * Security: normalizeError strips config.url (which carries ?key=AIza-... query param)
 * and config.params.key to mitigate R11 (Google-specific secret-leak surface).
 * See design §3.2 (Standard Provider Contract) and §10.5 R11 (normalizeError redaction).
 */

import { ProviderError } from './errors.mjs';
import { FACTS_SYSTEM_PROMPT } from './facts-prompt.mjs';
import { listedVectorSize } from '../pricing.mjs';

export const providerName = 'google';

export const supports = { embeddings: true, summarizer: true, facts: true };

const DEFAULT_EMBEDDING_MODEL = 'gemini-embedding-2';

export const defaults = {
  // 2026-10-23: Google's named replacements for gemini-2.0-flash (shut down 2026-06-01) and
  // text-embedding-004 (2026-01-14). gemini-embedding-2 returns 3072 dims when embedContent
  // sends no outputDimensionality (embed() below sends none). Not exercised live: the Gemini
  // account has been at quota 0 since 2026-05-01 (FIN1). A text-embedding-004 collection
  // mismatches this stamp at boot and needs a reindex (cli/reindex.mjs).
  summarizerModel: 'gemini-3.6-flash',
  embeddingModel: DEFAULT_EMBEDDING_MODEL,
  embeddingDim: listedVectorSize(providerName, DEFAULT_EMBEDDING_MODEL),
  factsModel: 'gemini-3.6-flash',
};

// The pricing table is the one place that lists vector sizes. A model it does not list still
// gets a stated size (the default's): without one mem0 would measure the model with a paid call,
// and the boot guard refuses an unlisted model anyway.
const embeddingDimOf = (model) => listedVectorSize(providerName, model) ?? defaults.embeddingDim;

// @google/genai 3.x sends Gemini Developer API calls to v1 unless told otherwise; 2.x sent
// v1beta. Stay on v1beta, the version every call here has used, so the SDK bump changes
// nothing on the wire: v1 cannot be tried live while the account's quota is 0 (FIN1), and
// Google lists model aliases that exist only on v1beta. Set through the SDK's own env
// variable, not `apiVersion` on our clients, so that mem0's Google embedder and LLM, which
// build their own client, follow it too. A value the operator exported wins. Pinned by
// test/provider/google-wire.test.mjs.
const GEMINI_API_VERSION = 'v1beta';
process.env.GOOGLE_GENAI_API_VERSION ||= GEMINI_API_VERSION;

export const requires = ['UM_GOOGLE_API_KEY', 'GOOGLE_API_KEY', 'GEMINI_API_KEY'];

export function resolveApiKey(env) {
  for (const name of requires) {
    if (env[name]) return env[name];
  }
  return null;
}

export function validateKeyFormat(key) {
  return typeof key === 'string' && key.startsWith('AIza');
}

export function embedderConfig(env) {
  const model = env.UM_EMBEDDING_MODEL || defaults.embeddingModel;
  return {
    provider: 'google',
    config: {
      model,
      apiKey: resolveApiKey(env),
      // Pre-set the dimension so mem0 doesn't auto-detect at boot — see
      // the parallel comment in provider/openai.mjs for the rationale.
      embeddingDims: embeddingDimOf(model),
    },
  };
}

export function factsLlmConfig(env) {
  return {
    provider: 'google',
    config: {
      model: env.UM_FACTS_MODEL || defaults.factsModel,
      apiKey: resolveApiKey(env),
    },
  };
}

export function extractUsage(raw) {
  return {
    tokensIn: raw?.usageMetadata?.promptTokenCount ?? 0,
    // Gemini 3 bills thinking as output but reports it apart, in thoughtsTokenCount
    // (the gemini-3.6-flash default thinks); without it computeCost under-counts.
    tokensOut: (raw?.usageMetadata?.candidatesTokenCount ?? 0) + (raw?.usageMetadata?.thoughtsTokenCount ?? 0),
  };
}

export function normalizeError(err) {
  // Whitelist-only approach: return only safe fields.
  // Google's secret-leak surface is in config.url (query string) and config.params.key.
  // This automatically drops all sensitive fields (config, request, response, etc.).
  const clean = {
    status: err?.status ?? err?.response?.status ?? 500,
    message: err?.message ?? 'provider error',
  };
  return clean;
}

export async function summarizerInvoke(prompt, opts = {}) {
  const { client: providedClient, env = process.env, model = defaults.summarizerModel, systemPrompt = '' } = opts;
  // UM_TEST_MOCK_SDK: short-circuit to canned response so smoke-gate boot
  // tests can spin the container up without real API calls (spec §9.4).
  // Mock shape mirrors the real return below: { content, usage }.
  // Strict `=== '1'` check matches the UM_SKIP_BOOT_SMOKE pattern — avoids
  // the string-truthy footgun where 'false'/'0' would silently activate.
  if (env.UM_TEST_MOCK_SDK === '1') {
    return {
      content: '[MOCK] google summary',
      usage: { tokensIn: 10, tokensOut: 5 },
    };
  }
  let client = providedClient;
  if (!client) {
    const apiKey = resolveApiKey(env);
    if (!apiKey) {
      throw new ProviderError({
        class: 'PROVIDER_CONFIG',
        provider: 'google',
        status: 401,
        message: `summarize backend=google requires one of: ${requires.join(', ')}`,
        retryable: false,
      });
    }
    const { GoogleGenAI } = await import('@google/genai');
    client = new GoogleGenAI({ apiKey });
  }
  let raw;
  try {
    raw = await client.models.generateContent({
      model,
      contents: [
        {
          role: 'user',
          parts: [{ text: prompt }],
        },
      ],
      ...(systemPrompt ? { config: { systemInstruction: systemPrompt } } : {}),
    });
  } catch (cause) {
    const norm = normalizeError(cause);
    throw new ProviderError({
      class: norm.status === 429 ? 'PROVIDER_RATELIMIT' : (norm.status >= 500 ? 'PROVIDER_UPSTREAM' : 'PROVIDER_CONFIG'),
      provider: 'google',
      status: norm.status,
      message: norm.message,
      retryable: norm.status === 429 || norm.status >= 500,
      cause: norm,
    });
  }
  // Google GenAI SDK returns text directly on the response object
  return {
    content: raw.text,
    usage: extractUsage(raw),
  };
}

export async function contradictionJudgeInvoke(prompt, opts = {}) {
  // Mirrors summarizerInvoke exactly — same auth, same client construction,
  // same mock-sdk short-circuit. The dispatcher passes systemPrompt with the
  // §3.4 temporal-context guard already embedded.
  const { client: providedClient, env = process.env, model = defaults.summarizerModel, systemPrompt = '' } = opts;
  if (env.UM_TEST_MOCK_SDK === '1') {
    return {
      content: JSON.stringify({ contradicts: false, confidence: 0.1, reasoning: '[MOCK] google judge' }),
      usage: { tokensIn: 10, tokensOut: 5 },
    };
  }
  let client = providedClient;
  if (!client) {
    const apiKey = resolveApiKey(env);
    if (!apiKey) {
      throw new ProviderError({
        class: 'PROVIDER_CONFIG',
        provider: 'google',
        status: 401,
        message: `contradiction judge backend=google requires one of: ${requires.join(', ')}`,
        retryable: false,
      });
    }
    const { GoogleGenAI } = await import('@google/genai');
    client = new GoogleGenAI({ apiKey });
  }
  let raw;
  try {
    raw = await client.models.generateContent({
      model,
      contents: [{ role: 'user', parts: [{ text: prompt }] }],
      // temperature:0 for deterministic supersession (D3.3 follow-up); systemInstruction when present.
      config: { temperature: 0, ...(systemPrompt ? { systemInstruction: systemPrompt } : {}) },
    });
  } catch (cause) {
    const norm = normalizeError(cause);
    throw new ProviderError({
      class: norm.status === 429 ? 'PROVIDER_RATELIMIT' : (norm.status >= 500 ? 'PROVIDER_UPSTREAM' : 'PROVIDER_CONFIG'),
      provider: 'google',
      status: norm.status,
      message: norm.message,
      retryable: norm.status === 429 || norm.status >= 500,
      cause: norm,
    });
  }
  // Google GenAI SDK returns text directly on the response object.
  return {
    content: raw.text,
    usage: extractUsage(raw),
  };
}

/**
 * The most UM puts in one embeddings request. Google states no limit for batchEmbedContents
 * (https://aistudio.google.com/api-reference/embeddings/batch-embed-contents, read 2026-12-17).
 * For the method before it, batchEmbedText, it states 100 texts (text_service.proto in
 * googleapis), so no more than that. `bytes` follows from no limit of Google's: it is the value
 * the OpenAI module uses, with which the batches were measured. It need not follow that one if
 * OpenAI's limit changes; a per-minute limit of a Google account is met by the retries.
 */
export const embedBatch = { texts: 100, bytes: 40_000 };

/** One embedContent call; `contents` is a text or a list of contents. Returns the vectors. */
async function requestEmbeddings(contents, { client: providedClient, env = process.env, model }) {
  let client = providedClient;
  if (!client) {
    const apiKey = resolveApiKey(env);
    if (!apiKey) {
      throw new ProviderError({
        class: 'PROVIDER_CONFIG',
        provider: 'google',
        status: 401,
        message: `embed backend=google requires one of: ${requires.join(', ')}`,
        retryable: false,
      });
    }
    const { GoogleGenAI } = await import('@google/genai');
    client = new GoogleGenAI({ apiKey });
  }
  let raw;
  try {
    raw = await client.models.embedContent({ model, contents });
  } catch (cause) {
    const norm = normalizeError(cause);
    throw new ProviderError({
      class: norm.status === 429 ? 'PROVIDER_RATELIMIT' : (norm.status >= 500 ? 'PROVIDER_UPSTREAM' : 'PROVIDER_CONFIG'),
      provider: 'google',
      status: norm.status,
      message: norm.message,
      retryable: norm.status === 429 || norm.status >= 500,
      cause: norm,
    });
  }
  // Google SDK returns `embeddings: [{ values: number[] }]`; confirm shape against
  // installed @google/genai version.
  return (raw?.embeddings ?? []).map((e) => e?.values);
}

export async function embed(text, opts = {}) {
  const { env = process.env, model = defaults.embeddingModel } = opts;
  if (env.UM_TEST_MOCK_SDK === '1') {
    return {
      vector: new Array(embeddingDimOf(model)).fill(0),
      usage: { tokensIn: 5, tokensOut: 0 },
    };
  }
  const [vec] = await requestEmbeddings(text, { ...opts, model });
  if (!Array.isArray(vec)) {
    throw new ProviderError({
      class: 'PROVIDER_UPSTREAM',
      provider: 'google',
      status: 500,
      message: 'google embedContent returned unexpected shape (no embeddings[0].values)',
      retryable: false,
    });
  }
  return {
    vector: vec,
    usage: { tokensIn: 0, tokensOut: 0 },  // google embed API does not always return tokenCount
  };
}

/**
 * The vectors of several texts, in the order of the texts, from one request (see embedBatch).
 * Each text is a content of its own: gemini-embedding-2 makes one vector for all the inputs
 * that are not (https://aistudio.google.com/docs/embeddings, "Embedding aggregation").
 */
export async function embedMany(texts, opts = {}) {
  const { env = process.env, model = defaults.embeddingModel } = opts;
  if (env.UM_TEST_MOCK_SDK === '1') {
    return {
      vectors: texts.map(() => new Array(embeddingDimOf(model)).fill(0)),
      usage: { tokensIn: 5 * texts.length, tokensOut: 0 },
    };
  }
  const contents = texts.map((text) => ({ role: 'user', parts: [{ text }] }));
  return { vectors: await requestEmbeddings(contents, { ...opts, model }), usage: { tokensIn: 0, tokensOut: 0 } };
}

// Facts prompt: shared v1.5.2 policy from facts-prompt.mjs since the #181 sync
// (pinned by test/provider-prompts-snapshot.test.mjs).

function parseFactsJson(content) {
  const stripped = (content ?? '').replace(/^```(?:json)?\s*|\s*```$/g, '').trim();
  try {
    const parsed = JSON.parse(stripped);
    if (Array.isArray(parsed?.facts) && parsed.facts.every((f) => typeof f === 'string')) return parsed.facts;
  } catch { /* fall through */ }
  return [];
}

export async function factsInvoke(text, opts = {}) {
  // temperature 0 by default, overridable — mirrors openai's facts pin (#181 sync;
  // determinism for dedup/supersession + run-to-run eval comparability).
  const { client: providedClient, env = process.env, model = defaults.factsModel, temperature = 0 } = opts;
  if (env.UM_TEST_MOCK_SDK === '1') {
    return { facts: ['[MOCK] google fact'], usage: { tokensIn: 10, tokensOut: 5 } };
  }
  let client = providedClient;
  if (!client) {
    const apiKey = resolveApiKey(env);
    if (!apiKey) {
      throw new ProviderError({
        class: 'PROVIDER_CONFIG',
        provider: 'google',
        status: 401,
        message: `facts backend=google requires one of: ${requires.join(', ')}`,
        retryable: false,
      });
    }
    const { GoogleGenAI } = await import('@google/genai');
    client = new GoogleGenAI({ apiKey });
  }
  let raw;
  try {
    raw = await client.models.generateContent({
      model,
      contents: [{ role: 'user', parts: [{ text }] }],
      config: {
        systemInstruction: FACTS_SYSTEM_PROMPT,
        ...(temperature !== undefined ? { temperature } : {}),
      },
    });
  } catch (cause) {
    const norm = normalizeError(cause);
    throw new ProviderError({
      class: norm.status === 429 ? 'PROVIDER_RATELIMIT' : (norm.status >= 500 ? 'PROVIDER_UPSTREAM' : 'PROVIDER_CONFIG'),
      provider: 'google',
      status: norm.status,
      message: norm.message,
      retryable: norm.status === 429 || norm.status >= 500,
      cause: norm,
    });
  }
  return {
    facts: parseFactsJson(raw.text),
    usage: extractUsage(raw),
  };
}
