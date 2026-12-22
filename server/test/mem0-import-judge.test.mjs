import test from 'node:test';
import assert from 'node:assert/strict';
import {
  parseJudgeResponse,
  KEEP_CATEGORIES,
  buildJudgeSystemPrompt,
  buildJudgeUserPrompt,
  judgeFacts,
} from '../../cli/lib/mem0-import-judge.mjs';

test('parseJudgeResponse: validates enum, derives keep, falls back to unjudged', () => {
  const ids = ['a', 'b', 'c', 'd', 'e'];
  const content = JSON.stringify({
    results: [
      { mem0_id: 'a', category: 'personal', reason: 'durable pref' },
      { mem0_id: 'b', category: 'dev', reason: 'project fact' },
      { mem0_id: 'c', category: 'ephemeral', reason: 'timestamp' },
      { mem0_id: 'd', category: 'banana', reason: 'hallucinated' }, // off-enum → unjudged
      // 'e' missing entirely → unjudged
    ],
  });
  const rows = parseJudgeResponse(content, ids);
  const by = Object.fromEntries(rows.map((r) => [r.mem0_id, r]));
  assert.equal(by.a.category, 'personal');
  assert.equal(by.a.keep, true);
  assert.equal(by.b.keep, true);
  assert.equal(by.c.category, 'ephemeral');
  assert.equal(by.c.keep, false);
  assert.equal(by.d.category, 'unjudged'); // off-enum is NOT a silent drop
  assert.equal(by.d.keep, false);
  assert.equal(by.e.category, 'unjudged'); // missing row preserved as unjudged
  assert.equal(rows.length, 5);
  assert.ok(KEEP_CATEGORIES.includes('personal') && KEEP_CATEGORIES.includes('dev'));
});

test('parseJudgeResponse: valid category but missing/empty reason → non-empty reason (manifest-safe)', () => {
  // The live gpt-4.1-nano judge sometimes returns a categorized row with no reason; the
  // manifest is fail-closed on empty reason, so normalizeRow must backfill a placeholder
  // while preserving the category. (Regression: surfaced on the first live --judge run.)
  const content = JSON.stringify({
    results: [
      { mem0_id: 'a', category: 'personal' },           // reason missing
      { mem0_id: 'b', category: 'dev', reason: '' },     // reason empty
      { mem0_id: 'c', category: 'junk', reason: '   ' }, // reason whitespace-only
    ],
  });
  const rows = parseJudgeResponse(content, ['a', 'b', 'c']);
  const by = Object.fromEntries(rows.map((r) => [r.mem0_id, r]));
  assert.equal(by.a.category, 'personal', 'category preserved despite missing reason');
  assert.equal(by.b.category, 'dev');
  for (const id of ['a', 'b', 'c']) {
    assert.equal(typeof by[id].reason, 'string');
    assert.notEqual(by[id].reason, '', `reason for ${id} must be non-empty (manifest is fail-closed)`);
  }
});

test('parseJudgeResponse: malformed JSON → all rows unjudged, none lost', () => {
  const rows = parseJudgeResponse('not json{', ['x', 'y']);
  assert.deepEqual(rows.map((r) => r.category), ['unjudged', 'unjudged']);
  assert.equal(rows.length, 2);
});

test('buildJudgeSystemPrompt names every category', () => {
  const sys = buildJudgeSystemPrompt();
  for (const c of ['personal', 'dev', 'ephemeral', 'stale_ops', 'junk', 'ops_domain']) {
    assert.ok(sys.includes(c), `system prompt must mention ${c}`);
  }
});

test('buildJudgeUserPrompt lists each fact with its id', () => {
  const u = buildJudgeUserPrompt([{ mem0_id: 'x1', text: 'Golden uses EST' }]);
  assert.ok(u.includes('x1') && u.includes('Golden uses EST'));
});

test('judgeFacts: batches, resumes (skips already-judged), survives a batch fault', async () => {
  const facts = [
    { mem0_id: 'a', text: 'never read .env' },
    { mem0_id: 'b', text: 'Date is 2026-04-15' },
    { mem0_id: 'c', text: 'edge-catcher is private' },
  ];
  const calls = [];
  const invoke = async (sys, user) => {
    calls.push(user);
    if (user.includes('b')) throw new Error('rate limit'); // fault on the batch containing b
    return {
      content: JSON.stringify({ results: [{ mem0_id: 'c', category: 'dev', reason: 'ok' }] }),
      usage: { tokensIn: 5, tokensOut: 2 },
    };
  };
  // alreadyJudged contains 'a' → must be skipped (not re-invoked)
  const errors = [];
  const onError = (err, ids) => errors.push([err.message, ids]);
  const rows = await judgeFacts(facts, { invoke, batchSize: 1, alreadyJudged: new Set(['a']), onError });
  const by = Object.fromEntries(rows.map((r) => [r.mem0_id, r]));
  assert.equal(by.a, undefined, 'already-judged fact is not re-judged');
  assert.equal(by.b.category, 'unjudged', 'faulted batch → unjudged, not lost');
  assert.equal(by.c.category, 'dev');
  assert.ok(!calls.some((u) => u.includes("'a'")), 'no invoke for already-judged a');
  assert.deepEqual(errors, [['rate limit', ['b']]], 'the fault is reported, with the facts it left out');
});

for (const [what, content, missed, says] of [
  ['prose', 'Sure! '.repeat(50), ['a', 'b'], JSON.stringify('Sure! '.repeat(20))],
  ['one fact left out', JSON.stringify({ results: [{ mem0_id: 'a', category: 'dev', reason: 'ok' }] }), ['b'], '{\\"results\\"'],
  ['a category that does not exist', JSON.stringify({ results: [{ mem0_id: 'a', category: 'dev' }, { mem0_id: 'b', category: 'misc' }] }), ['b'], '{\\"results\\"'],
  ['nothing', '', ['a', 'b'], 'was empty'],
]) {
  test(`judgeFacts: a reply of ${what} is reported, with the facts it gave no verdict and how it began`, async () => {
    const errors = [];
    const rows = await judgeFacts([{ mem0_id: 'a', text: 'x' }, { mem0_id: 'b', text: 'y' }], {
      invoke: async () => ({ content }),
      onError: (err, ids) => errors.push([err.message, ids]),
    });
    assert.deepEqual(rows.filter((r) => r.category === 'unjudged').map((r) => r.mem0_id), missed);
    assert.equal(errors.length, 1);
    assert.deepEqual(errors[0][1], missed);
    assert.ok(errors[0][0].includes(says), errors[0][0]);
    if (content.length > 120) assert.ok(!errors[0][0].includes(content), 'a long reply is cut short');
  });
}
