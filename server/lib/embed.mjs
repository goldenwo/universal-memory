/**
 * server/lib/embed.mjs — Embedding-surface dispatch: env-to-mem0 embedder-config translation.
 *
 * UM_EMBEDDING_PROVIDER selects the embedding provider (openai | google | ollama).
 * Anthropic does NOT support embeddings and is rejected with a helpful error.
 *
 * Produces a mem0 embedder config block: { provider, config: {...} }
 * consumed by `new Memory({ embedder: ..., ... })` at construction time.
 * mem0 OSS handles actual provider calls internally.
 *
 * See design §4.1 (mem0 config-translation pattern).
 *
 * G2: in addition to the config translator above, this module exposes an
 * embed() orchestrator so direct (non-mem0) embed call sites and tests can
 * exercise um_provider_* metrics emission. The metric surface label is
 * 'embed' (SINGULAR), bridging from registry surface key 'embeddings'
 * (plural) per spec §8.3 enum and the §3.2 capability table.
 */

import { providers, getProvider, supportingProviders } from './provider/registry.mjs';
import { computeCost, isVectorSize, listedVectorSize } from './pricing.mjs';
import { PROVIDER_METRICS, NOOP_METRICS, PROVIDER_METRICS_ADAPTER, SURFACES } from './metrics.mjs';
import { ProviderError } from './provider/errors.mjs';

export const EMBEDDING_BACKENDS = Object.fromEntries(
  Object.entries(providers).filter(([_, p]) => p.supports.embeddings),
);

export function getEmbedderConfig(env) {
  const name = env.UM_EMBEDDING_PROVIDER || 'openai';
  const provider = getProvider(name);
  if (!provider.supports.embeddings) {
    throw new Error(`${name} does not support embeddings; valid: ${supportingProviders('embeddings').join(', ')}`);
  }
  return provider.embedderConfig(env);
}

/**
 * The vector size to expect of (provider, model): what the embedding stamp records and the
 * boot guard checks. A listed model's size is the pricing table's. A self-hosted provider
 * (`skipModelValidation`, e.g. ollama) runs whatever the operator pulled, so no table can list
 * it and its size is measured. For any other provider an unlisted model is a registry gap,
 * never something to measure: the caller must refuse.
 *
 * @param {object} args
 * @param {string} args.provider
 * @param {string} args.model
 * @param {() => number|Promise<number>} args.measure - the size the live model returns
 * @returns {Promise<number|undefined>} undefined = not known; never write it to a stamp
 */
export async function expectedEmbeddingDim({ provider, model, measure }) {
  const listed = listedVectorSize(provider, model);
  if (listed !== undefined) return listed;
  if (!providers[provider]?.defaults?.skipModelValidation) return undefined;
  const size = await measure();
  return isVectorSize(size) ? size : undefined;
}

export { isVectorSize };

/**
 * Embed text via the selected provider, emitting um_provider_* metrics
 * (spec §8.3) on success and error paths.
 *
 * Uses surface label 'embed' (singular) per §8.3 metric-label enum, NOT the
 * plural registry key 'embeddings' (capability table).
 *
 * @param {string} text
 * @param {object} ctx
 * @param {string} [ctx.provider]            - Provider name (default: env.UM_EMBEDDING_PROVIDER || 'openai')
 * @param {string} [ctx.model]               - Model override
 * @param {object} [ctx._providerOverride]   - Test seam: object with `embed(text, opts)` method
 * @param {object} [ctx.metrics]             - DI metrics sink ({ counter, histogram }); defaults to no-op
 * @returns {Promise<{vector: number[], tokensIn: number, tokensOut: number, costUsd: number}>}
 */
export async function embed(text, ctx = {}) {
  const { raw, ...rest } = await callProvider(ctx, (provider, opts) => provider.embed(text, opts));
  return { vector: raw.vector ?? raw.embedding, ...rest };
}

/**
 * Embed several texts in one request, with the metrics of one. At most what embedBatchOf()
 * says for the same `ctx`; a single text is the same call as embed().
 *
 * @param {string[]} texts
 * @param {object} ctx - as for embed()
 * @returns {Promise<{vectors: number[][], tokensIn: number, tokensOut: number, costUsd: number}>}
 *   `vectors[i]` is the vector of `texts[i]`
 */
export async function embedMany(texts, ctx = {}) {
  if (texts.length === 1) {
    const { vector, ...rest } = await embed(texts[0], ctx);
    return { vectors: [vector], ...rest };
  }
  const { raw, ...rest } = await callProvider(ctx, (provider, opts) => provider.embedMany(texts, opts));
  const { vectors } = raw;
  // A vector stored with another text's payload would never be noticed. Its own: not one that
  // the list inherits (a reply can name `__proto__` as the place of a vector).
  if (vectors?.length !== texts.length || !texts.every((_, i) => Object.hasOwn(vectors, i) && Array.isArray(vectors[i]) && vectors[i].length > 0)) {
    throw new ProviderError({
      class: 'PROVIDER_UPSTREAM',
      provider: rest.provider,
      status: 500,
      message: `${rest.provider} did not return one vector for each of the ${texts.length} texts in the request`,
      retryable: false,
    });
  }
  return { vectors, ...rest };
}

/**
 * The most that one embedMany() request may hold: a number of texts, and of bytes over all of
 * them (a single text may be longer). One text for a provider without embedMany().
 *
 * @param {object} [ctx] - `provider` and `_providerOverride`, as for embed()
 * @returns {{ texts: number, bytes: number }}
 */
export function embedBatchOf(ctx = {}) {
  return providerOf(ctx).provider.embedBatch ?? { texts: 1, bytes: Infinity };
}

function providerOf(ctx) {
  const providerName = ctx.provider ?? process.env.UM_EMBEDDING_PROVIDER ?? 'openai';
  const provider = ctx._providerOverride ?? getProvider(providerName);
  const supportsEmbeddings = ctx._providerOverride
    ? true
    : provider.supports?.embeddings === true;
  if (!supportsEmbeddings) {
    throw new Error(`${providerName} does not support embeddings; valid: ${supportingProviders('embeddings').join(', ')}`);
  }
  return { providerName, provider };
}

/** Runs `call(provider, opts)` for the provider and model of `ctx`, with the um_provider_* metrics. */
async function callProvider(ctx, call) {
  const { providerName, provider } = providerOf(ctx);
  // `||`: a blank variable means the default here as it does in embedderConfig and the boot guard.
  const model = ctx.model ?? (process.env.UM_EMBEDDING_MODEL || provider.defaults?.embeddingModel);

  // Production default: PROVIDER_METRICS_ADAPTER actually inc's the prom-client
  // Counter/Histogram instances. Tests can inject NOOP_METRICS for silence
  // or a fake adapter to capture calls.
  const metrics = ctx.metrics ?? PROVIDER_METRICS_ADAPTER;
  // SINGULAR per spec §8.3 — bridges from registry surface key 'embeddings'.
  const surface = SURFACES.EMBED;
  const labels = { provider: providerName, model, surface };
  const startNs = process.hrtime.bigint();

  // The provider's embed() returns { vector, usage: { tokensIn, tokensOut } }.
  // After v0.8 G2, every provider in EMBEDDING_BACKENDS exports embed(). The
  // guard that previously short-circuited here was a transition-phase aid;
  // a missing method now becomes a TypeError at the call below — fail-loud.

  let raw;
  try {
    raw = await call(provider, { ...ctx, model });
  } catch (err) {
    metrics.counter(
      PROVIDER_METRICS.ERRORS_TOTAL,
      { ...labels, error_class: err?.class ?? 'UNKNOWN' },
      1,
    );
    throw err;
  }
  const elapsedSec = Number(process.hrtime.bigint() - startNs) / 1e9;

  const tokensIn = raw.usage?.tokensIn ?? raw.tokensIn ?? 0;
  const tokensOut = raw.usage?.tokensOut ?? raw.tokensOut ?? 0;
  const costUsd = providerName === 'ollama' ? 0 : computeCost(providerName, model, tokensIn, tokensOut);

  metrics.counter(PROVIDER_METRICS.TOKENS_TOTAL, { ...labels, direction: 'in' }, tokensIn);
  metrics.counter(PROVIDER_METRICS.TOKENS_TOTAL, { ...labels, direction: 'out' }, tokensOut);
  metrics.counter(PROVIDER_METRICS.COST_USD_TOTAL, labels, costUsd);
  metrics.histogram(PROVIDER_METRICS.REQUEST_DURATION_SECONDS, labels, elapsedSec);

  return { raw, tokensIn, tokensOut, costUsd, provider: providerName, model };
}
