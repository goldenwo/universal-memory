// server/test/recall-judge-paraphrase-check.test.mjs — the #392 paraphrase-pair check, offline.
// The check runs every phrasing through the real judgeRecall; here the judge is a fake client
// (the _providerOverride seam), so no API call is made. The keyed run is the CLI, on demand.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { fileURLToPath } from 'node:url';
import { judgeRecall, normalizeFact, RECALL_SYSTEM_PROMPT } from '../lib/extraction-grader.mjs';
import { loadPairs, validatePairs, runParaphraseCheck, plannedCalls } from '../eval/recall-judge-paraphrase-check.mjs';

const PAIRS = fileURLToPath(new URL('../eval/recall-judge-paraphrase-pairs.jsonl', import.meta.url));

/** The GOLD and EXTRACTED lines of a recall prompt, as the judge reads them. */
function readRecallPrompt(prompt) {
  const [goldPart, extractedPart] = prompt.split('\n\nEXTRACTED facts');
  const lines = (part) => part.split('\n').slice(1).map((l) => l.replace(/^\d+\. /, ''));
  return { gold: lines(goldPart), extracted: lines(extractedPart) };
}

/** A fake judge: `decide(gold, extracted)` per gold fact, answered as the real judge would. */
const fakeJudge = (decide, seen = []) => ({
  _providerOverride: {
    answerGradeInvoke: async (prompt, opts) => {
      seen.push({ prompt, opts });
      const { gold, extracted } = readRecallPrompt(prompt);
      return { content: JSON.stringify({ goldMatched: gold.map((g) => decide(g, extracted)), reasoning: 'fake' }), usage: { tokensIn: 3, tokensOut: 2 } };
    },
  },
});

// --- judgeRecall: the recall question alone, the same prompt judgeExtraction sends ---

test('judgeRecall: one call, the recall prompt with both lists normalised, no INPUT', async () => {
  const seen = [];
  const v = await judgeRecall(['The user works in engineering.'], ['the writer moved to engineering'],
    fakeJudge((g, ex) => ex.includes('The user moved to engineering'), seen));
  assert.equal(seen.length, 1);
  assert.equal(seen[0].opts.systemPrompt, RECALL_SYSTEM_PROMPT);
  assert.equal(seen[0].prompt, 'GOLD facts (1):\n1. The user works in engineering\n\nEXTRACTED facts (1):\n1. The user moved to engineering');
  assert.deepEqual([v.ok, v.goldMatched, v.calls.length, v.calls[0].question], [true, [true], 1, 'recall']);
  assert.deepEqual(v.usage, { tokensIn: 3, tokensOut: 2 });
});

test('judgeRecall: an unusable answer or a thrown call is fail-safe (ok:false, all false, its cause)', async () => {
  const bad = await judgeRecall(['g1', 'g2'], ['e1'], { _providerOverride: { answerGradeInvoke: async () => ({ content: '{"goldMatched":[true]}' }) } });
  assert.deepEqual([bad.ok, bad.failCause, bad.goldMatched], [false, 'misaligned', [false, false]]);
  const threw = await judgeRecall(['g1'], ['e1'], { _providerOverride: { answerGradeInvoke: async () => { throw new Error('429'); } } });
  assert.deepEqual([threw.ok, threw.failCause, threw.goldMatched], [false, 'invoke-error', [false]]);
});

test('judgeRecall: nothing extracted → all false without a call', async () => {
  const seen = [];
  const v = await judgeRecall(['g1'], [], fakeJudge(() => true, seen));
  assert.deepEqual([seen.length, v.ok, v.goldMatched, v.calls], [0, true, [false], []]);
});

// --- The pair set ---

test('the committed pair set is valid and covers the rows #392 names', async () => {
  const pairs = await loadPairs(PAIRS);
  assert.deepEqual(validatePairs(pairs), []);
  const paraphrases = pairs.filter((p) => p.expected);
  const negatives = pairs.filter((p) => !p.expected);
  assert.ok(paraphrases.length >= 8, `paraphrase items: ${paraphrases.length}`);
  assert.ok(negatives.length >= 6, `negative controls: ${negatives.length}`);
  for (const row of ['e21', 'e24', 'e38', 'c02']) assert.ok(pairs.some((p) => p.id === `p-${row}`), `p-${row} missing`);
  // Most paraphrase items must still differ after normalising, or the check tests the
  // normaliser, not the judge.
  const judgeOnly = paraphrases.filter((p) => new Set(p.phrasings.map(normalizeFact)).size > 1);
  assert.ok(judgeOnly.length >= paraphrases.length - 2, `items the normaliser does not collapse: ${judgeOnly.length}`);
  assert.equal(plannedCalls(pairs), pairs.reduce((n, p) => n + p.phrasings.length, 0));
});

test('validatePairs: names each malformed item', () => {
  const problems = validatePairs([
    { id: 'a', gold: 'The user lives in Oakland', phrasings: ['The writer lives in Oakland'], expected: true },
    { id: 'a', gold: 'g', phrasings: ['x', 'y'], expected: true },
    { id: 'b', gold: '', phrasings: ['x', 'y'], expected: true },
    { id: 'c', gold: 'g', phrasings: ['x'], expected: 'no' },
    { id: 'd', gold: 'The user lives in Oakland', phrasings: ['the writer lives in Oakland.'], expected: false },
  ]);
  assert.deepEqual(problems, [
    'a: a paraphrase item needs at least two phrasings',
    'a: duplicate id',
    'b: gold must be a non-empty string',
    'c: expected must be true or false',
    'd: a negative control phrasing normalises to its gold',
  ]);
  assert.deepEqual(validatePairs([{ id: 'p', gold: 'g', phrasings: ['x', 'y'], expected: true }]),
    ['the set needs at least one paraphrase item and one negative control']);
});

// --- The check ---

const SMALL = [
  { id: 'p1', gold: 'The user works in engineering', phrasings: ['The writer works in engineering', 'The user is an engineer'], expected: true },
  { id: 'x1', gold: 'The user works in engineering', phrasings: ['The user works in product'], expected: false },
];

test('runParaphraseCheck: a judge that gets every item right passes (top control)', async () => {
  const truth = new Map([['The user works in engineering', new Set(['The user works in engineering', 'The user is an engineer'])]]);
  const r = await runParaphraseCheck(SMALL, fakeJudge((g, ex) => ex.some((e) => truth.get(g)?.has(e))));
  assert.equal(r.pass, true);
  assert.deepEqual(r.summary, {
    paraphrase: { items: 1, consistent: 1, matched: 1 }, negative: { items: 1, held: 1 },
    errors: 0, calls: 3, usage: { tokensIn: 9, tokensOut: 6 },
  });
  assert.deepEqual(r.rows.map((row) => [row.id, row.status, row.verdicts]), [['p1', 'pass', [true, true]], ['x1', 'pass', [false]]]);
});

test('runParaphraseCheck: a judge that matches everything fails on the negative control', async () => {
  const r = await runParaphraseCheck(SMALL, fakeJudge(() => true));
  assert.equal(r.pass, false);
  assert.deepEqual(r.summary.negative, { items: 1, held: 0 });
  assert.equal(r.rows.find((row) => row.id === 'x1').status, 'matched-negative');
});

test('runParaphraseCheck: a judge that matches nothing is consistent but fails (bottom control)', async () => {
  const r = await runParaphraseCheck(SMALL, fakeJudge(() => false));
  assert.equal(r.pass, false);
  assert.deepEqual(r.summary.paraphrase, { items: 1, consistent: 1, matched: 0 });
  assert.equal(r.rows.find((row) => row.id === 'p1').status, 'missed');
});

test('runParaphraseCheck: different verdicts on one fact\'s phrasings are a split, not consistent', async () => {
  const r = await runParaphraseCheck(SMALL, fakeJudge((g, ex) => ex.includes('The user works in engineering')));
  assert.equal(r.pass, false);
  assert.deepEqual(r.summary.paraphrase, { items: 1, consistent: 0, matched: 0 });
  const p1 = r.rows.find((row) => row.id === 'p1');
  assert.deepEqual([p1.status, p1.verdicts], ['split', [true, false]]);
});

test('runParaphraseCheck: a judge error is unmeasured — never consistent, never a pass', async () => {
  let n = 0;
  const flaky = { _providerOverride: { answerGradeInvoke: async () => {
    n += 1;
    if (n === 2) throw new Error('500');
    return { content: JSON.stringify({ goldMatched: [true] }), usage: {} };
  } } };
  const r = await runParaphraseCheck(SMALL, flaky);
  assert.equal(r.pass, false);
  assert.equal(r.summary.errors, 1);
  assert.deepEqual(r.summary.paraphrase, { items: 1, consistent: 0, matched: 0 });
  const p1 = r.rows.find((row) => row.id === 'p1');
  assert.deepEqual([p1.status, p1.verdicts, p1.failCauses], ['error', [true, null], [null, 'invoke-error']]);
});

test('runParaphraseCheck: a judge that reads only the words cannot split an item the normaliser collapses', async () => {
  // The 4o-mini failure on e21, simulated: a judge that compares exact strings. Before the
  // normaliser the two e21 phrasings reached it as different strings; now they reach it as one.
  const pairs = await loadPairs(PAIRS);
  const e21 = pairs.filter((p) => p.id === 'p-e21');
  const exact = fakeJudge((g, ex) => ex.includes('The user moved from product to engineering in January'));
  const r = await runParaphraseCheck(e21, exact);
  const row = r.rows[0];
  assert.equal(row.collapsedByNormalizer, true);
  assert.deepEqual([row.status, row.verdicts], ['pass', [true, true]]);
});

test('runParaphraseCheck: each row keeps its phrasings, verdicts and judge call records', async () => {
  const r = await runParaphraseCheck(SMALL, fakeJudge(() => false));
  const p1 = r.rows.find((row) => row.id === 'p1');
  assert.deepEqual(p1.phrasings, SMALL[0].phrasings);
  assert.equal(p1.collapsedByNormalizer, false);
  assert.equal(p1.calls.length, 2);
  assert.equal(p1.calls[0].question, 'recall');
});
