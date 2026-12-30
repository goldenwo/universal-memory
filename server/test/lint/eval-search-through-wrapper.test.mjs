// server/test/lint/eval-search-through-wrapper.test.mjs — an evaluation gives doSearch the memory
// the server gives it: a mem0 Memory inside wrapMem0Read.
//
// mem0 3.x's own search() refuses UM's filters, so doSearch on a bare Memory throws. Eight
// evaluations did that from the move to mem0 3.x until 1.34.0, and nothing noticed, because they
// need a key and no check runs them. The other way round is as wrong and does not throw: a mem0
// arm inside the wrapper is UM's search, not mem0's, and finds nothing mem0 wrote.
//
// A mem0 arm also checks that mem0's keyword search is on: a collection the evaluation creates
// for it switches that off, and mem0 only warns.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const EVAL = fileURLToPath(new URL('../../eval/', import.meta.url));

/** Whether `name` holds a wrapped Memory at `at`; undefined when it is no const declared above. */
function isWrapped(text, name, at) {
  const value = [...text.slice(0, at).matchAll(new RegExp(`const ${name} = (?:await )?([^;]*)`, 'g'))].at(-1)?.[1];
  if (value === undefined) return undefined;
  if (value.startsWith('wrapMem0Read(')) return true;
  const helper = value.match(/^(\w+)\(/)?.[1];
  return helper !== undefined && new RegExp(
    `const ${helper} = [^;]*?=> wrapMem0Read\\(|function ${helper}\\((?:(?!return )[^])*return wrapMem0Read\\(`,
  ).test(text);
}

function scan(text) {
  const problems = [];
  let checked = 0;
  for (const m of text.matchAll(/doSearch\([^;]*?\{ memory(?:: (\w+))? \}/g)) {
    const name = m[1] ?? 'memory';
    const wrapped = isWrapped(text, name, m.index);
    if (wrapped !== undefined) checked++;
    if (wrapped === false) problems.push(`doSearch gets a bare Memory: ${name}`);
  }
  for (const m of text.matchAll(/(\w+)\.search\([^;]*?\buser_id\b/g)) {
    if (isWrapped(text, m[1], m.index)) problems.push(`mem0's own search goes through the wrapper: ${m[1]}`);
    if (!/await assertMem0KeywordSearch\(/.test(text)) problems.push(`mem0 may search without its keyword search: ${m[1]}`);
  }
  if (/\bdoSearch\(/.test(text) && /new Memory\(/.test(text) && !/wrapMem0Read\(/.test(text)) {
    problems.push('calls doSearch and never wrapMem0Read');
  }
  return { problems, checked };
}

const scripts = readdirSync(EVAL, { withFileTypes: true, recursive: true })
  .filter((entry) => entry.isFile() && entry.name.endsWith('.mjs'))
  .map((entry) => join(entry.parentPath, entry.name))
  .map((file) => ({ name: relative(EVAL, file).split(sep).join('/'), ...scan(readFileSync(file, 'utf8')) }));

test('every evaluation searches UM through wrapMem0Read, and mem0 without it but with its keyword search', () => {
  assert.deepEqual(scripts.filter((s) => s.problems.length).map((s) => `${s.name}: ${s.problems.join('; ')}`), []);
});

test('the scan reads the scripts it is for', () => {
  const read = new Set(scripts.filter((s) => s.checked > 0).map((s) => s.name));
  const meant = scripts.map((s) => s.name).filter((n) => /^(?:compare-.*|cross-session-eval|exact-token-eval)\.mjs$/.test(n));
  assert.ok(meant.length >= 8, `found ${meant.length}`);
  assert.deepEqual(meant.filter((n) => !read.has(n)), []);
});

test('the scan catches all three mistakes (positive control)', () => {
  const helper = 'const makeMem = (c) => new Memory({ c });\n';
  const umSearch = 'await doSearch(r.query, 10, false, true, { memory: mem });\n';
  const mem0Alone = 'await mem.search(r.query, { filters: { user_id: USER }, topK: 10 });\n';
  const mem0Search = `await assertMem0KeywordSearch(client, col);\n${mem0Alone}`;
  const problems = (text) => scan(text).problems.length;

  assert.ok(problems(`${helper}const mem = makeMem(col);\n${umSearch}`), 'bare, by a helper');
  assert.ok(problems('const memory = new Memory({ a });\nawait doSearch(q, 50, false, true, { memory });\n'), 'bare, direct');
  assert.ok(problems('async function make(v) {\n  return new Memory({ v });\n}\nfunction other() { return wrapMem0Read(x); }\n'
    + 'const memory = await make(v);\nawait doSearch(q, 10, false, true, { memory });\n'), 'bare, by a function');
  assert.ok(problems(`${helper}const mem = wrapMem0Read(makeMem(col));\n${mem0Search}`), 'mem0 arm wrapped');
  assert.ok(problems(`${helper}const mem = makeMem(col);\n${mem0Alone}`), 'keyword search not checked');

  assert.equal(problems(`${helper}const mem = wrapMem0Read(makeMem(a));\n${umSearch}const mem = makeMem(b);\n${mem0Search}`), 0);
  assert.equal(problems('async function make(v) {\n  return wrapMem0Read(new Memory({ v }));\n}\n'
    + 'const memory = await make(v);\nawait doSearch(q, 10, false, true, { memory });\n'), 0);
});
