/**
 * recall-judge-paraphrase-check.mjs — #392. Does the extraction eval's recall judge give the
 * same verdict to one fact in different words, and keep different facts apart?
 *
 * Each item in the pair set is a GOLD fact and one or more EXTRACTED phrasings:
 *   - a paraphrase item (expected: true) has two or more phrasings of the gold fact; every one
 *     must be judged a match, so the item is consistent (one verdict) and right;
 *   - a negative control (expected: false) has phrasings of a DIFFERENT fact; none may match.
 * Each phrasing is one judgeRecall call (gold [G], extracted [P]) — the same prompt, normaliser
 * and model the fidelity eval's recall question uses. A judge error makes its item 'error':
 * unmeasured, never consistent and never a pass.
 *
 * The unit suite runs this against a fake client (test/recall-judge-paraphrase-check.test.mjs).
 * The live judge runs only on demand, and every call is paid:
 *   node --env-file=.env eval/recall-judge-paraphrase-check.mjs --pairs eval/recall-judge-paraphrase-pairs.jsonl --out eval/results/<date>-392-paraphrase-check.json
 *   --model <id> overrides the grader model (default: UM_EXTRACTION_GRADER_MODEL, then the
 *   library's fallback). Exit 0 = pass, 1 = a split, miss, matched negative or error, 2 = bad
 *   pairs file or no key (nothing is called).
 */
import { fileURLToPath } from 'node:url';
import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { dirname } from 'node:path';
import { createHash } from 'node:crypto';
import { judgeRecall, normalizeFact, EXTRACTION_GRADER_FALLBACK_MODEL } from '../lib/extraction-grader.mjs';

/** The pair set: one JSON object per non-blank line. */
export async function loadPairs(path) {
  const text = await readFile(path, 'utf8');
  return text.split('\n').filter((line) => line.trim()).map((line) => JSON.parse(line));
}

/** Every problem with the pair set, as '<id>: <problem>' lines; [] when it is usable. */
export function validatePairs(pairs) {
  const problems = [];
  const ids = new Set();
  for (const p of pairs) {
    if (ids.has(p.id)) problems.push(`${p.id}: duplicate id`);
    ids.add(p.id);
    if (typeof p.gold !== 'string' || !p.gold.trim()) { problems.push(`${p.id}: gold must be a non-empty string`); continue; }
    if (typeof p.expected !== 'boolean') { problems.push(`${p.id}: expected must be true or false`); continue; }
    const phrasings = Array.isArray(p.phrasings) ? p.phrasings.filter((x) => typeof x === 'string' && x.trim()) : [];
    if (p.expected && phrasings.length < 2) problems.push(`${p.id}: a paraphrase item needs at least two phrasings`);
    if (!p.expected && phrasings.length < 1) problems.push(`${p.id}: a negative control needs a phrasing`);
    if (!p.expected && phrasings.some((x) => normalizeFact(x) === normalizeFact(p.gold))) {
      problems.push(`${p.id}: a negative control phrasing normalises to its gold`);
    }
  }
  if (!pairs.some((p) => p.expected === true) || !pairs.some((p) => p.expected === false)) {
    problems.push('the set needs at least one paraphrase item and one negative control');
  }
  return problems;
}

/** Judge calls a run of this set makes: one per phrasing. */
export const plannedCalls = (pairs) => pairs.reduce((n, p) => n + p.phrasings.length, 0);

/** An item's status from its verdicts (null = the judge call failed). */
function statusOf(expected, verdicts) {
  if (verdicts.includes(null)) return 'error';
  if (!expected) return verdicts.some(Boolean) ? 'matched-negative' : 'pass';
  if (new Set(verdicts).size > 1) return 'split';
  return verdicts[0] ? 'pass' : 'missed';
}

/**
 * Judge every phrasing of every item, one call at a time.
 * @param {object[]} pairs  - a validated pair set
 * @param {object} judgeOpts - passed to judgeRecall ({model}, or {_providerOverride} in tests)
 */
export async function runParaphraseCheck(pairs, judgeOpts = {}) {
  const rows = [];
  const usage = { tokensIn: 0, tokensOut: 0 };
  let calls = 0;
  let errors = 0;
  for (const p of pairs) {
    const verdicts = [];
    const failCauses = [];
    const callRecords = [];
    for (const phrasing of p.phrasings) {
      const v = await judgeRecall([p.gold], [phrasing], judgeOpts);
      calls += 1;
      usage.tokensIn += v.usage?.tokensIn ?? 0;
      usage.tokensOut += v.usage?.tokensOut ?? 0;
      callRecords.push(...(v.calls ?? []));
      verdicts.push(v.ok ? v.goldMatched[0] : null);
      failCauses.push(v.ok ? null : v.failCause);
      if (!v.ok) errors += 1;
    }
    rows.push({
      id: p.id, expected: p.expected, gold: p.gold, phrasings: p.phrasings,
      // True when the normaliser alone makes every phrasing one string: the judge never sees
      // a difference, so the item tests the normaliser more than the judge.
      collapsedByNormalizer: new Set(p.phrasings.map(normalizeFact)).size === 1,
      status: statusOf(p.expected, verdicts), verdicts,
      ...(failCauses.some(Boolean) ? { failCauses } : {}),
      calls: callRecords,
    });
  }
  const paraphrases = rows.filter((r) => r.expected);
  const negatives = rows.filter((r) => !r.expected);
  const summary = {
    paraphrase: {
      items: paraphrases.length,
      consistent: paraphrases.filter((r) => r.status === 'pass' || r.status === 'missed').length,
      matched: paraphrases.filter((r) => r.status === 'pass').length,
    },
    negative: { items: negatives.length, held: negatives.filter((r) => r.status === 'pass').length },
    errors, calls, usage,
  };
  return { pass: rows.every((r) => r.status === 'pass'), summary, rows };
}

function parseArgs(argv) {
  const args = {};
  for (let i = 2; i < argv.length; i++) {
    if (argv[i] === '--pairs') args.pairs = argv[++i];
    else if (argv[i] === '--out') args.out = argv[++i];
    else if (argv[i] === '--model') args.model = argv[++i];
  }
  return args;
}

async function cliMain() {
  const args = parseArgs(process.argv);
  if (!args.pairs) {
    console.error('Usage: recall-judge-paraphrase-check.mjs --pairs <pairs.jsonl> [--out <result.json>] [--model <id>]');
    process.exit(2);
  }
  const pairs = await loadPairs(args.pairs);
  const problems = validatePairs(pairs);
  if (problems.length) {
    console.error(`[paraphrase-check] the pair set is not usable (nothing was called):\n  ${problems.join('\n  ')}`);
    process.exit(2);
  }
  if (!process.env.OPENAI_API_KEY) {
    console.error('[paraphrase-check] OPENAI_API_KEY not set — run: node --env-file=.env eval/recall-judge-paraphrase-check.mjs --pairs eval/recall-judge-paraphrase-pairs.jsonl');
    process.exit(2);
  }
  const model = args.model || process.env.UM_EXTRACTION_GRADER_MODEL || EXTRACTION_GRADER_FALLBACK_MODEL;
  console.log(`[paraphrase-check] judge=${model} items=${pairs.length} calls=${plannedCalls(pairs)}`);

  const run = await runParaphraseCheck(pairs, { model });
  const timestamp = new Date().toISOString();
  const result = {
    timestamp, judgeModel: model, pairs: args.pairs,
    pairsSha256: createHash('sha256').update(await readFile(args.pairs)).digest('hex'),
    ...run,
  };
  const out = args.out ?? fileURLToPath(new URL(`./results/${timestamp.slice(0, 10)}-392-paraphrase-check.json`, import.meta.url));
  await mkdir(dirname(out), { recursive: true });
  await writeFile(out, JSON.stringify(result, null, 2) + '\n', 'utf8');

  const s = run.summary;
  console.log(`[paraphrase-check] pass=${run.pass} paraphrase consistent=${s.paraphrase.consistent}/${s.paraphrase.items} matched=${s.paraphrase.matched}/${s.paraphrase.items} negative held=${s.negative.held}/${s.negative.items} errors=${s.errors} tokensIn=${s.usage.tokensIn} tokensOut=${s.usage.tokensOut}`);
  for (const r of run.rows.filter((row) => row.status !== 'pass')) {
    console.log(`  ${r.id} ${r.status}: ${r.phrasings.map((x, i) => `${JSON.stringify(x)}=${r.verdicts[i]}`).join(', ')}`);
  }
  console.log(`[paraphrase-check] written to ${out}`);
  if (!run.pass) process.exit(1);
}

const IS_MAIN = process.argv[1] === fileURLToPath(import.meta.url);
if (IS_MAIN) cliMain().catch((e) => { console.error('[paraphrase-check] FATAL:', e?.message ?? e); process.exit(1); });
