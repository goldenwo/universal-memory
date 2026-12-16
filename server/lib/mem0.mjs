/**
 * server/lib/mem0.mjs — the one place UM loads mem0.
 *
 * mem0 reports usage to PostHog on every start and on a share of calls unless MEM0_TELEMETRY
 * is "false", and it reads the variable once, when the package loads. The README promises no
 * telemetry, so the variable is set here, before the import below. That import is dynamic
 * because a static one would run first.
 *
 * Telemetry is opt-in: an operator turns it on with MEM0_TELEMETRY=true. Any other value
 * means off, because mem0 alone would read "0" or "off" as on.
 *
 * Pinned by test/mem0-telemetry.test.mjs; test/lint/mem0-one-importer.test.mjs keeps every
 * other module from loading mem0 directly.
 */

if (process.env.MEM0_TELEMETRY?.trim().toLowerCase() !== 'true') process.env.MEM0_TELEMETRY = 'false';

export const { Memory } = await import('mem0ai/oss');
