// server/test/extraction-grader.test.mjs — offline parse/fail-safe tests for judgeExtraction.
// Uses the _providerOverride seam (a fake answerGradeInvoke); no live SDK.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { judgeExtraction, EXTRACTION_GRADER_FALLBACK_MODEL, normalizeFact, RECALL_SYSTEM_PROMPT, PRECISION_SYSTEM_PROMPT } from '../lib/extraction-grader.mjs';

const fake = (content) => ({ answerGradeInvoke: async () => ({ content, usage: { tokensIn: 1, tokensOut: 1 } }) });

test('judgeExtraction: parses aligned boolean arrays', async () => {
  const r = await judgeExtraction('in', ['g1', 'g2'], ['e1'], {
    _providerOverride: fake(JSON.stringify({ goldMatched: [true, false], extractedSupported: [true], reasoning: 'x' })),
  });
  assert.equal(r.ok, true);
  assert.deepEqual(r.goldMatched, [true, false]);
  assert.deepEqual(r.extractedSupported, [true]);
});

test('judgeExtraction: length mismatch → fail-safe ok:false', async () => {
  const r = await judgeExtraction('in', ['g1', 'g2'], ['e1'], {
    _providerOverride: fake(JSON.stringify({ goldMatched: [true], extractedSupported: [true] })),
  });
  assert.equal(r.ok, false);
  assert.deepEqual(r.goldMatched, [false, false]); // fail-safe shape matches the asked-about lengths
  assert.deepEqual(r.extractedSupported, [false]);
});

test('judgeExtraction: malformed JSON → fail-safe ok:false', async () => {
  const r = await judgeExtraction('in', ['g1'], ['e1', 'e2'], { _providerOverride: fake('not json') });
  assert.equal(r.ok, false);
  assert.deepEqual(r.goldMatched, [false]);
  assert.deepEqual(r.extractedSupported, [false, false]);
});

test('judgeExtraction: strips ```json fences before parsing', async () => {
  const r = await judgeExtraction('in', ['g1'], ['e1'], {
    _providerOverride: fake('```json\n{"goldMatched":[true],"extractedSupported":[false]}\n```'),
  });
  assert.equal(r.ok, true);
  assert.deepEqual(r.goldMatched, [true]);
  assert.deepEqual(r.extractedSupported, [false]);
});

// --- #181: failCause distinguishes WHY ok:false (infra-flake carve-out signal) ---

test('judgeExtraction failCause: throwing invoke → invoke-error (the re-run candidate class)', async () => {
  const r = await judgeExtraction('in', ['g1'], ['e1'], {
    _providerOverride: { answerGradeInvoke: async () => { throw new Error('429 simulated'); } },
  });
  assert.equal(r.ok, false);
  assert.equal(r.failCause, 'invoke-error');
});

test('judgeExtraction failCause: malformed JSON → parse-fail', async () => {
  const r = await judgeExtraction('in', ['g1'], ['e1'], { _providerOverride: fake('not json') });
  assert.equal(r.ok, false);
  assert.equal(r.failCause, 'parse-fail');
});

test('judgeExtraction failCause: length mismatch → misaligned', async () => {
  const r = await judgeExtraction('in', ['g1', 'g2'], ['e1'], {
    _providerOverride: fake(JSON.stringify({ goldMatched: [true], extractedSupported: [true], reasoning: 'x' })),
  });
  assert.equal(r.ok, false);
  assert.equal(r.failCause, 'misaligned');
});

test('judgeExtraction failCause: override without answerGradeInvoke → no-invoke', async () => {
  const r = await judgeExtraction('in', ['g1'], ['e1'], { _providerOverride: {}, provider: 'not-a-provider' });
  assert.equal(r.ok, false);
  assert.equal(r.failCause, 'no-invoke');
});

test('judgeExtraction: an empty extracted list matches no gold fact, without asking the judge', async () => {
  // Measured 2026-10-20 (always-abstain control): given EXTRACTED (0), gpt-4o-mini marked gold
  // facts matched on 49 of 50 rows — reading them off the INPUT — so an abstaining extractor
  // paid no recall cost. Nothing extracted can express a gold fact; the answer is fixed.
  let called = false;
  const override = { answerGradeInvoke: async () => { called = true; return { content: '{"goldMatched":[true,true],"extractedSupported":[],"reasoning":"x"}' }; } };
  const v = await judgeExtraction('Alice moved to Berlin and works at Acme.', ['Alice lives in Berlin', 'Alice works at Acme'], [], { _providerOverride: override });
  assert.equal(called, false);
  assert.deepEqual(v.goldMatched, [false, false]);
  assert.deepEqual(v.extractedSupported, []);
  assert.equal(v.ok, true);
});

test('judgeExtraction: recall is judged without the INPUT, precision without the GOLD list', async () => {
  // Measured 2026-10-20 (first-gold control): with INPUT in view, gpt-4o-mini credited gold
  // facts the EXTRACTED list did not contain on 17 of 17 multi-fact rows (recall 0.973 where
  // 56/77 = 0.727 was right). Recall compares the two lists only; precision needs the INPUT.
  const prompts = [];
  const override = { answerGradeInvoke: async (prompt, opts) => {
    prompts.push({ prompt, system: opts.systemPrompt });
    return { content: JSON.stringify({ goldMatched: [true, false], extractedSupported: [true], reasoning: 'x' }), usage: { tokensIn: 2, tokensOut: 1 } };
  } };
  const v = await judgeExtraction('SECRET-INPUT-TEXT standup at 9:30am, capped at 15 minutes',
    ['GOLD-ONE standup is at 9:30am', 'GOLD-TWO standup is capped at 15 minutes'], ['standup is at 9:30am'], { _providerOverride: override });
  assert.equal(prompts.length, 2);
  const recall = prompts.find((p) => p.prompt.includes('GOLD-ONE'));
  const precision = prompts.find((p) => p.prompt.includes('SECRET-INPUT-TEXT'));
  assert.ok(recall && precision && recall !== precision);
  assert.equal(recall.prompt.includes('SECRET-INPUT-TEXT'), false, 'recall prompt must not carry the INPUT');
  assert.equal(precision.prompt.includes('GOLD-ONE'), false, 'precision prompt must not carry the GOLD list');
  assert.deepEqual(v.goldMatched, [true, false]);
  assert.deepEqual(v.extractedSupported, [true]);
  assert.equal(v.ok, true);
  assert.deepEqual(v.usage, { tokensIn: 4, tokensOut: 2 });
});

// --- The fallback grader model (model migration Phase B, G's verdict) ---

// gpt-5.6-luna was the only eligible extraction grader in Phase B window 2 (0c4ca22), and is
// preferred over the gpt-6-luna facts default anyway (no same-model grading). It is the
// library's fallback and the fidelity eval's default; opts.model and the env still win.
test('judgeExtraction: model resolves opts.model → UM_EXTRACTION_GRADER_MODEL → gpt-5.6-luna', async () => {
  assert.equal(EXTRACTION_GRADER_FALLBACK_MODEL, 'gpt-5.6-luna');
  const seen = [];
  const override = { answerGradeInvoke: async (prompt, opts) => {
    seen.push(opts.model);
    return { content: JSON.stringify({ goldMatched: [true], extractedSupported: [true], reasoning: 'x' }), usage: {} };
  } };
  const saved = process.env.UM_EXTRACTION_GRADER_MODEL;
  try {
    process.env.UM_EXTRACTION_GRADER_MODEL = ''; // blank = unset
    await judgeExtraction('in', ['g'], ['e'], { _providerOverride: override });
    process.env.UM_EXTRACTION_GRADER_MODEL = 'env-model';
    await judgeExtraction('in', ['g'], ['e'], { _providerOverride: override });
    await judgeExtraction('in', ['g'], ['e'], { _providerOverride: override, model: 'opts-model' });
  } finally {
    if (saved === undefined) delete process.env.UM_EXTRACTION_GRADER_MODEL; else process.env.UM_EXTRACTION_GRADER_MODEL = saved;
  }
  assert.deepEqual(seen, ['gpt-5.6-luna', 'gpt-5.6-luna', 'env-model', 'env-model', 'opts-model', 'opts-model']);
});

// --- R1 call records, per judge call (model migration Phase B, spec R1) ---

test('judgeExtraction: passes each judge call\'s R1 fields through in calls[], recall first, with its latency', async () => {
  const override = { answerGradeInvoke: async (prompt) => {
    const recall = prompt.startsWith('GOLD');
    return {
      content: JSON.stringify(recall ? { goldMatched: [true] } : { extractedSupported: [false] }),
      usage: { tokensIn: 1, tokensOut: 1 },
      requestParams: { model: 'm', max_tokens: 768 }, servedModel: recall ? 'm-r' : 'm-p',
      systemFingerprint: null, reasoningTokens: 0, stopReason: 'stop',
    };
  } };
  const v = await judgeExtraction('in', ['g1'], ['e1'], { _providerOverride: override });
  assert.equal(v.calls.length, 2);
  assert.deepEqual(v.calls.map((c) => [c.question, c.ok, c.servedModel]), [['recall', true, 'm-r'], ['precision', true, 'm-p']]);
  for (const c of v.calls) {
    assert.deepEqual(c.requestParams, { model: 'm', max_tokens: 768 });
    assert.equal(c.stopReason, 'stop');
    assert.equal(typeof c.ms, 'number');
  }
});

test('judgeExtraction: a failed call keeps its own failCause in calls[]; an invoke-error call has no response fields', async () => {
  const override = { answerGradeInvoke: async (prompt) => {
    if (prompt.startsWith('GOLD')) throw new Error('500');
    return { content: 'not json', usage: {}, requestParams: { model: 'm' }, servedModel: 'm', systemFingerprint: null, reasoningTokens: 0, stopReason: 'length' };
  } };
  const v = await judgeExtraction('in', ['g1'], ['e1'], { _providerOverride: override });
  assert.equal(v.ok, false);
  const [recall, precision] = v.calls;
  assert.deepEqual([recall.ok, recall.failCause, 'requestParams' in recall], [false, 'invoke-error', false]);
  assert.deepEqual([precision.ok, precision.failCause, precision.stopReason], [false, 'parse-fail', 'length']);
});

test('judgeExtraction: nothing extracted → no judge calls recorded', async () => {
  const v = await judgeExtraction('in', ['g1'], [], { _providerOverride: fake('{}') });
  assert.deepEqual(v.calls, []);
});

// --- #392: the recall judge sees both lists normalised the same way ---
//
// Measured 2026-10-20 (#391, judge gpt-4o-mini): the GOLD-vs-EXTRACTED call gave different
// verdicts to the same fact in different surface forms. normalizeFact removes the differences
// that carry no meaning, on both lists, before the recall call. Each rule comes from a recorded
// row; the scope pins at the end say what it deliberately leaves to the judge.

test('normalizeFact: a trailing period does not change the fact (e21)', () => {
  // e21: nano and Haiku 5.5 extracted this sentence; only Haiku's period differed, and only
  // Haiku's copy was judged a match.
  assert.equal(
    normalizeFact('The writer moved from product to engineering in January.'),
    normalizeFact('The writer moved from product to engineering in January'),
  );
});

test('normalizeFact: strips trailing . ! ; , : runs and nothing inside the fact', () => {
  assert.equal(normalizeFact("The user's email is sam@acme.io."), "The user's email is sam@acme.io");
  assert.equal(normalizeFact('The rent will be $2,150.'), 'The rent will be $2,150');
  assert.equal(normalizeFact('The standup is at 9:30am!;'), 'The standup is at 9:30am');
  assert.equal(normalizeFact('The release is v1.31.1, ...'), 'The release is v1.31.1');
});

test('normalizeFact: keeps a trailing question mark, bracket or quote (they carry meaning)', () => {
  assert.equal(normalizeFact('Is the API rate limit 600?'), 'Is the API rate limit 600?');
  assert.equal(normalizeFact('The team uses Postgres (version 16)'), 'The team uses Postgres (version 16)');
  assert.equal(normalizeFact('The motto is "ship it"'), 'The motto is "ship it"');
});

test('normalizeFact: trims and collapses white space', () => {
  assert.equal(normalizeFact('  The team \t runs\non  GCP \n'), 'The team runs on GCP');
});

test('normalizeFact: capitalises a lower-case first word only (e24), never folds the rest', () => {
  // e24: nano's "the writer's email ..." started lower-case; gold and Haiku started upper-case.
  assert.equal(normalizeFact('the team runs on GCP'), 'The team runs on GCP');
  // A mixed-case first word is a name, not a sentence start: left alone.
  assert.equal(normalizeFact('iPhone builds run on macOS'), 'iPhone builds run on macOS');
  assert.equal(normalizeFact('eBPF probes are enabled'), 'eBPF probes are enabled');
  // Case inside the fact carries meaning (IT vs it, US vs us): untouched.
  assert.equal(normalizeFact('The IT team uses Go in the US region'), 'The IT team uses Go in the US region');
});

test('normalizeFact: "the writer" and "the operator" are "the user" (e21, e24, n70)', () => {
  // The facts prompt's outputs call the person "the writer" (1,058 times in the recorded runs)
  // or "the operator" (152); the gold lists say "the user" or "the operator". All three name
  // the one person a single-user instance belongs to.
  assert.equal(normalizeFact("the writer's email is sam@acme.io"), "The user's email is sam@acme.io");
  assert.equal(normalizeFact('The writer moved to Oakland.'), 'The user moved to Oakland');
  assert.equal(normalizeFact("The operator's Traillog archive is live"), "The user's Traillog archive is live");
  assert.equal(normalizeFact('The scribe-bot ran while the operator was out'), 'The scribe-bot ran while the user was out');
  assert.equal(normalizeFact('The Writer prefers tabs'), 'The user prefers tabs');
});

test('normalizeFact: leaves "writer"/"operator" alone when they are not the person (role, plural, "of")', () => {
  assert.equal(normalizeFact('The user is a writer'), 'The user is a writer');
  assert.equal(normalizeFact('The user works as an operator'), 'The user works as an operator');
  assert.equal(normalizeFact('The writers of the RFC disagree'), 'The writers of the RFC disagree');
  assert.equal(normalizeFact('The operators reconcile CRDs'), 'The operators reconcile CRDs');
  assert.equal(normalizeFact('The writer of the RFC is Priya'), 'The writer of the RFC is Priya');
  assert.equal(normalizeFact('The rewriter handles imports'), 'The rewriter handles imports');
});

test('normalizeFact: scope pin — team, organization, system and author are NOT folded (left to the judge)', () => {
  // c02, e14 and e38 differ in the noun, not the referent: "the organization" / "the system"
  // vs "the team". Folding those would make "the user" and "the user's team" one subject.
  // "The author" (n69) names a third party as often as the user. The paraphrase-pair check
  // (eval/recall-judge-paraphrase-check.mjs) measures how the judge handles them instead.
  assert.equal(normalizeFact('the organization no longer deploys on Fridays'), 'The organization no longer deploys on Fridays');
  assert.equal(normalizeFact('the system runs on GCP'), 'The system runs on GCP');
  assert.equal(normalizeFact('The author corrected the cause'), 'The author corrected the cause');
  assert.notEqual(normalizeFact('the system runs on GCP'), normalizeFact('The team runs on GCP'));
});

test('normalizeFact: the named rows — what it collapses and what it leaves', () => {
  // e21 nano vs Haiku: identical after normalising.
  assert.equal(normalizeFact('The writer moved from product to engineering in January'),
    normalizeFact('The writer moved from product to engineering in January.'));
  // e24 nano vs gold: identical after normalising.
  assert.equal(normalizeFact("the writer's email is sam@acme.io"), normalizeFact("The user's email is sam@acme.io"));
  // e24 Haiku keeps "email address": a wording difference the judge must still handle.
  assert.notEqual(normalizeFact("The writer's email address is sam@acme.io."), normalizeFact("The user's email is sam@acme.io"));
  // c02 nano vs Haiku: organization vs team stays.
  assert.notEqual(normalizeFact('the organization no longer deploys on Fridays'),
    normalizeFact('The team no longer deploys on Fridays.'));
});

test('judgeExtraction: the recall call sees both lists normalised; the precision call sees EXTRACTED as written', async () => {
  const prompts = [];
  const override = { answerGradeInvoke: async (prompt, opts) => {
    prompts.push({ prompt, system: opts.systemPrompt });
    return { content: JSON.stringify({ goldMatched: [true], extractedSupported: [true, true], reasoning: 'x' }), usage: {} };
  } };
  const v = await judgeExtraction('I moved from product to engineering in January.',
    ['The user works in engineering.'],
    ['the writer moved from product to engineering in January.', '  The  writer   is in engineering '], { _providerOverride: override });
  assert.equal(v.ok, true);
  const recall = prompts.find((p) => p.prompt.startsWith('GOLD'));
  const precision = prompts.find((p) => p.prompt.startsWith('INPUT'));
  assert.ok(recall.prompt.includes('1. The user works in engineering\n'), recall.prompt);
  assert.ok(recall.prompt.includes('1. The user moved from product to engineering in January\n'), recall.prompt);
  assert.ok(recall.prompt.endsWith('2. The user is in engineering'), recall.prompt);
  assert.ok(precision.prompt.includes('1. the writer moved from product to engineering in January.\n'), precision.prompt);
  assert.ok(precision.prompt.endsWith('2.   The  writer   is in engineering '), precision.prompt);
});

test('RECALL_SYSTEM_PROMPT: one subject rule — the user\'s own group or setup is the user\'s subject (#392: e14, e38)', () => {
  // The keyed paraphrase check split, in all 4 runs, on "the organization" / "the system" /
  // "the writer's systems" vs a gold about "the team". The normaliser leaves those words alone
  // (they are not the person), so the recall prompt says how to read them.
  const rule = RECALL_SYSTEM_PROMPT.slice(RECALL_SYSTEM_PROMPT.indexOf('Subjects:'));
  assert.ok(RECALL_SYSTEM_PROMPT.includes('Subjects:'), 'no subject rule');
  for (const word of ['the team', 'the organization', 'the system', 'infrastructure']) {
    assert.ok(rule.includes(word), `subject rule does not name ${word}`);
  }
  // The rule must not license matching a named third party (x-referent: the writer's manager)
  // or loosen values, polarity or time (x-value, x-negation, x-role).
  assert.match(rule, /named third party[^.]*different subject/);
  assert.match(rule, /value, polarity and time must still agree/);
  // Precision checks EXTRACTED against the INPUT; it gets no subject rule.
  assert.ok(!PRECISION_SYSTEM_PROMPT.includes('Subjects:'));
});
