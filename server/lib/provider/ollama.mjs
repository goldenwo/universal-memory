/**
 * server/lib/provider/ollama.mjs — Ollama implementation of the Standard Provider Contract.
 *
 * Supports all three surfaces: embeddings (nomic-embed-text, dim 768),
 * summarizer (llama3), and facts (llama3).
 *
 * Auth: None. Ollama is local-only; no API keys or authentication required.
 * Optional: OLLAMA_HOST env var to override default 'http://localhost:11434'.
 *
 * R5 mitigation (§10.5): probeModel() function validates that the user's
 * selected model is already pulled into the local Ollama instance before
 * attempting requests.
 *
 * See design §3.2 (Standard Provider Contract) for the full interface spec.
 */

import { ProviderError } from './errors.mjs';
import { FACTS_SYSTEM_PROMPT } from './facts-prompt.mjs';

export const providerName = 'ollama';

export const supports = { embeddings: true, summarizer: true, facts: true };

export const defaults = {
  summarizerModel: 'llama3',
  embeddingModel: 'nomic-embed-text',
  embeddingDim: 768,
  factsModel: 'llama3',
  // Adv-5: ollama-class providers (user-managed local model pulls) are exempt
  // from PRICING-driven model-existence validation. Future LM Studio / llama.cpp
  // / vllm modules can opt in by declaring this same flag. It also means the
  // vector size is measured (expectedEmbeddingDim in embed.mjs), so
  // embedderConfig must not state embeddingDims: mem0 would take that instead.
  skipModelValidation: true,
};

export const requires = [];

export function resolveApiKey(env) {
  // Ollama has no API keys; iterate empty requires, always return null
  for (const name of requires) {
    if (env[name]) return env[name];
  }
  return null;
}

export function validateKeyFormat(key) {
  // No key validation for local Ollama; always return true
  return true;
}

export function embedderConfig(env) {
  return {
    provider: 'ollama',
    config: {
      baseURL: env.OLLAMA_HOST || 'http://localhost:11434',
      model: env.UM_EMBEDDING_MODEL || defaults.embeddingModel,
      // No embeddingDims: the operator picks the model, so mem0 embeds one probe
      // at boot (pulling the model first if it has to) and creates the collection
      // at the size it got. Stating the default model's 768 here gave every other
      // model a collection it could not write to. The mock has no model to measure.
      ...(env.UM_TEST_MOCK_SDK === '1' ? { embeddingDims: defaults.embeddingDim } : {}),
    },
  };
}

export function factsLlmConfig(env) {
  return {
    provider: 'ollama',
    config: {
      baseURL: env.OLLAMA_HOST || 'http://localhost:11434',
      model: env.UM_FACTS_MODEL || defaults.factsModel,
    },
  };
}

export function extractUsage(raw) {
  return {
    tokensIn: raw?.prompt_eval_count ?? 0,
    tokensOut: raw?.eval_count ?? 0,
  };
}

export function normalizeError(err) {
  // Whitelist approach: return only {status, message}
  return {
    status: err?.status ?? err?.response?.status ?? 500,
    message: err?.message ?? 'provider error',
  };
}

export async function summarizerInvoke(prompt, { fetch = globalThis.fetch, host = process.env.OLLAMA_HOST || 'http://localhost:11434', model = defaults.summarizerModel, systemPrompt = '' }) {
  // UM_TEST_MOCK_SDK: short-circuit to canned response so smoke-gate boot
  // tests can spin the container up without a real Ollama daemon (spec §9.4).
  // Mock shape mirrors the real return below: { content, usage }.
  // Strict `=== '1'` check matches the UM_SKIP_BOOT_SMOKE pattern — avoids
  // the string-truthy footgun where 'false'/'0' would silently activate.
  if (process.env.UM_TEST_MOCK_SDK === '1') {
    return {
      content: '[MOCK] ollama summary',
      usage: { tokensIn: 10, tokensOut: 5 },
    };
  }
  let res;
  try {
    res = await fetch(`${host}/api/generate`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ model, prompt, system: systemPrompt || undefined, stream: false }),
    });
  } catch (cause) {
    throw new ProviderError({
      class: 'PROVIDER_UPSTREAM',
      provider: 'ollama',
      status: 0,
      message: cause.message,
      retryable: true,
      cause,
    });
  }
  if (!res.ok) {
    const text = await res.text().catch(() => '');
    throw new ProviderError({
      class: res.status === 429 ? 'PROVIDER_RATELIMIT' : (res.status >= 500 ? 'PROVIDER_UPSTREAM' : 'PROVIDER_CONFIG'),
      provider: 'ollama',
      status: res.status,
      message: text || `ollama HTTP ${res.status}`,
      retryable: res.status === 429 || res.status >= 500,
    });
  }
  const raw = await res.json();
  return {
    content: raw.response,
    usage: extractUsage(raw),
  };
}

// No embedMany(): a reindex sends Ollama one text at a time. Ollama documents no limit for a list
// of texts (/api/embed), but the time goes into its model, not into the requests: a whole reindex
// of 1,100 entries took 37 s this way and 28 s in batches (0.40.22, nomic-embed-text on a CPU,
// measured 2026-12-17). /api/embed also cuts a text that is too long, unless told not to, where
// this endpoint refuses it.
export async function embed(text, { fetch = globalThis.fetch, host = process.env.OLLAMA_HOST || 'http://localhost:11434', model = defaults.embeddingModel } = {}) {
  if (process.env.UM_TEST_MOCK_SDK === '1') {
    return { vector: new Array(defaults.embeddingDim).fill(0), usage: { tokensIn: 0, tokensOut: 0 } };
  }
  let res;
  try {
    res = await fetch(`${host}/api/embeddings`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ model, prompt: text }),
    });
  } catch (cause) {
    throw new ProviderError({
      class: 'PROVIDER_UPSTREAM',
      provider: 'ollama',
      status: 0,
      message: cause.message,
      retryable: true,
      cause,
    });
  }
  if (!res.ok) {
    const body = await res.text().catch(() => '');
    throw new ProviderError({
      class: res.status === 429 ? 'PROVIDER_RATELIMIT' : (res.status >= 500 ? 'PROVIDER_UPSTREAM' : 'PROVIDER_CONFIG'),
      provider: 'ollama',
      status: res.status,
      message: body || `ollama HTTP ${res.status}`,
      retryable: res.status === 429 || res.status >= 500,
    });
  }
  const raw = await res.json();
  return {
    vector: raw.embedding,
    usage: { tokensIn: 0, tokensOut: 0 },
  };
}

export async function contradictionJudgeInvoke(prompt, { fetch = globalThis.fetch, host = process.env.OLLAMA_HOST || 'http://localhost:11434', model = defaults.summarizerModel, systemPrompt = '' }) {
  // Mirrors summarizerInvoke exactly: destructured params (ollama divergence),
  // reads process.env.UM_TEST_MOCK_SDK directly (not via passed env).
  if (process.env.UM_TEST_MOCK_SDK === '1') {
    return {
      content: JSON.stringify({ contradicts: false, confidence: 0.1, reasoning: '[MOCK] ollama judge' }),
      usage: { tokensIn: 10, tokensOut: 5 },
    };
  }
  let res;
  try {
    res = await fetch(`${host}/api/generate`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ model, prompt, system: systemPrompt || undefined, stream: false, options: { temperature: 0 } }),
    });
  } catch (cause) {
    throw new ProviderError({
      class: 'PROVIDER_UPSTREAM',
      provider: 'ollama',
      status: 0,
      message: cause.message,
      retryable: true,
      cause,
    });
  }
  if (!res.ok) {
    const text = await res.text().catch(() => '');
    throw new ProviderError({
      class: res.status === 429 ? 'PROVIDER_RATELIMIT' : (res.status >= 500 ? 'PROVIDER_UPSTREAM' : 'PROVIDER_CONFIG'),
      provider: 'ollama',
      status: res.status,
      message: text || `ollama HTTP ${res.status}`,
      retryable: res.status === 429 || res.status >= 500,
    });
  }
  const raw = await res.json();
  return {
    content: raw.response,
    usage: extractUsage(raw),
  };
}

/**
 * probeModel — R5 mitigation: validate that the user-selected model is
 * actually pulled into the local Ollama instance before attempting requests.
 *
 * Fetches /api/tags, checks if models[].name === model.
 *
 * @param {string} host - Ollama host URL (e.g. 'http://localhost:11434')
 * @param {string} model - Model name to probe (e.g. 'llama3')
 * @param {Object} opts - Options object { fetch }
 * @param {Function} opts.fetch - Fetch implementation (defaults to globalThis.fetch)
 * @returns {Promise<boolean>} - true if model found, false if absent
 * @throws {ProviderError} - on network/host unreachable errors
 */
export async function probeModel(host, model, { fetch: customFetch = globalThis.fetch } = {}) {
  // UM_TEST_MOCK_SDK: short-circuit to a fake model-found response so the
  // smoke-gate boot path does not need a live Ollama daemon (spec §9.4).
  // Returns true unconditionally — the mock-sdk gate is about clean boot,
  // not validating model existence semantics.
  // Strict `=== '1'` check matches the UM_SKIP_BOOT_SMOKE pattern — avoids
  // the string-truthy footgun where 'false'/'0' would silently activate.
  if (process.env.UM_TEST_MOCK_SDK === '1') {
    return true;
  }
  let res;
  try {
    res = await customFetch(`${host}/api/tags`);
  } catch (cause) {
    throw new ProviderError({
      class: 'PROVIDER_UPSTREAM',
      provider: 'ollama',
      status: 0,
      message: `ollama probeModel failed: ${cause.message}`,
      retryable: false,
      cause,
    });
  }
  if (!res.ok) {
    throw new ProviderError({
      class: 'PROVIDER_UPSTREAM',
      provider: 'ollama',
      status: res.status,
      message: `ollama tags HTTP ${res.status}`,
      retryable: false,
    });
  }
  const data = await res.json();
  return Array.isArray(data?.models) && data.models.some((m) => m.name === model);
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

// temperature 0 by default, overridable — mirrors openai's facts pin (#181 sync;
// determinism for dedup/supersession + run-to-run eval comparability).
export async function factsInvoke(text, { fetch = globalThis.fetch, host = process.env.OLLAMA_HOST || 'http://localhost:11434', model = defaults.factsModel, temperature = 0 } = {}) {
  if (process.env.UM_TEST_MOCK_SDK === '1') {
    return { facts: ['[MOCK] ollama fact'], usage: { tokensIn: 10, tokensOut: 5 } };
  }
  // Ollama's `system` field on /api/generate is supported but inconsistent
  // across versions. Inline the system prompt before the user text — same
  // semantics, robust across local model variations.
  const composed = `${FACTS_SYSTEM_PROMPT}\n\n---\n\n${text}`;
  let res;
  try {
    res = await fetch(`${host}/api/generate`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ model, prompt: composed, stream: false, options: { temperature } }),
    });
  } catch (cause) {
    throw new ProviderError({
      class: 'PROVIDER_UPSTREAM', provider: 'ollama', status: 0,
      message: cause.message, retryable: true, cause,
    });
  }
  if (!res.ok) {
    const body = await res.text().catch(() => '');
    throw new ProviderError({
      class: res.status === 429 ? 'PROVIDER_RATELIMIT' : (res.status >= 500 ? 'PROVIDER_UPSTREAM' : 'PROVIDER_CONFIG'),
      provider: 'ollama', status: res.status,
      message: body || `ollama HTTP ${res.status}`,
      retryable: res.status === 429 || res.status >= 500,
    });
  }
  const raw = await res.json();
  return {
    facts: parseFactsJson(raw.response),
    usage: extractUsage(raw),
  };
}
