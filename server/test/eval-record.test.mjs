/** Where an evaluation writes its record: never over an earlier one, unless --out names it. */

import test from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { outArg, writeRecord } from '../eval/lib/record.mjs';
import { tempDir } from './helpers/tmpdir.mjs';

const now = new Date('2026-12-30T10:00:00Z');
const read = (file) => JSON.parse(readFileSync(file, 'utf8'));

test('without --out each run gets a file of its own, and earlier records stay as they are', async () => {
  const dir = tempDir('um-record-');
  writeFileSync(join(dir, '2026-06-19-recall-run1.json'), '{"june":true}');
  const options = { argv: ['node', 'x.mjs'], dir, now };
  assert.equal(await writeRecord('recall', { run: 1 }, options), join(dir, '2026-12-30-recall-run1.json'));
  assert.equal(await writeRecord('recall', { run: 2 }, options), join(dir, '2026-12-30-recall-run2.json'));
  assert.deepEqual(readdirSync(dir).sort(), ['2026-06-19-recall-run1.json', '2026-12-30-recall-run1.json', '2026-12-30-recall-run2.json']);
  assert.deepEqual(read(join(dir, '2026-06-19-recall-run1.json')), { june: true });
  assert.deepEqual(read(join(dir, '2026-12-30-recall-run1.json')), { run: 1 });
});

test('--out names the file, in a folder that may not exist yet, and replaces what is there', async () => {
  const dir = tempDir('um-record-');
  const out = join(dir, 'new', 'mine.json');
  const options = { argv: ['node', 'x.mjs', '--out', out], dir, now };
  assert.equal(await writeRecord('recall', { run: 1 }, options), out);
  await writeRecord('recall', { run: 2 }, options);
  assert.deepEqual(read(out), { run: 2 });
  assert.deepEqual(readdirSync(dir), ['new']);
});

test('latest: the same record once more, under a name every run replaces', async () => {
  const dir = tempDir('um-record-');
  const options = { argv: [], dir, now, latest: true };
  await writeRecord('recall', { run: 1 }, options);
  await writeRecord('recall', { run: 2 }, options);
  assert.deepEqual(read(join(dir, 'recall-latest.json')), { run: 2 });
  assert.deepEqual(read(join(dir, '2026-12-30-recall-run1.json')), { run: 1 });
});

test('outArg', () => {
  assert.equal(outArg(['node', 'x', '--out', 'a.json']), 'a.json');
  assert.equal(outArg(['node', 'x']), undefined);
  assert.equal(outArg(['node', 'x', '--out']), undefined);
});
