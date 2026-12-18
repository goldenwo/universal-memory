/**
 * server/lib/provider/errors.mjs — unified error taxonomy for provider modules.
 *
 * Each provider's `normalizeError` (see design §3.2) wraps its native error
 * shape into one of three classes:
 *   PROVIDER_CONFIG    — 4xx other than 429 (bad key, malformed model, missing
 *                        field). Not retryable; surface to operator.
 *   PROVIDER_UPSTREAM  — 5xx + network failures. Retryable.
 *   PROVIDER_RATELIMIT — 429. Retryable with backoff (caller honours
 *                        `Retry-After` if present on `cause`).
 *
 * Class enum is enforced at construction; an unknown class throws synchronously
 * to fail-loud on typos. `retryable` is strict `=== true` so providers must
 * opt in explicitly — `undefined` and truthy non-bools both yield `false`.
 */

const VALID_CLASSES = new Set(['PROVIDER_CONFIG', 'PROVIDER_UPSTREAM', 'PROVIDER_RATELIMIT']);

/**
 * The statuses of a PROVIDER_CONFIG error with which a provider refuses a request for what it
 * holds: a text too long, or too much in one request. Any other, such as a key or a model that
 * it does not accept, is the same for every request. cli/reindex.mjs sends a request refused
 * with one of these again in parts, down to the one entry that is refused, and names that entry;
 * a provider module has to give its errors the status the provider answered with.
 *
 * Known to be inexact: Google answers 400 for a key it does not accept as well, so that is
 * narrowed down too. The message then holds what Google said about the key.
 */
export const REFUSED_FOR_ITS_CONTENT = new Set([400, 413, 422]);

export class ProviderError extends Error {
  constructor({ class: errClass, provider, status, message, retryable, cause }) {
    super(message, cause === undefined ? undefined : { cause });
    if (!VALID_CLASSES.has(errClass)) {
      throw new Error(`ProviderError class must be one of ${[...VALID_CLASSES].join('|')}; got ${errClass}`);
    }
    this.name = 'ProviderError';
    this.class = errClass;
    this.provider = provider;
    this.status = status;
    this.retryable = retryable === true;
    // No explicit `this.cause = cause` — super() handled it as a non-enumerable own property
    // (matches native Error semantics; prevents pino/JSON-stringify from leaking cause into logs).
  }
}
