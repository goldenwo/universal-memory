// server/test/lint/mem0-one-importer.test.mjs — mem0 is loaded only through lib/mem0.mjs.
//
// mem0 reads MEM0_TELEMETRY once, when the package loads, and lib/mem0.mjs sets it first. One
// direct import elsewhere that happens to run earlier turns usage reporting back on for the
// whole process, so the server, the CLIs, the eval harnesses and the tests all go through it.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = fileURLToPath(new URL('../../../', import.meta.url));
const ROOTS = [join(REPO, 'server'), join(REPO, 'cli')];
const SKIPPED_DIRS = new Set(['node_modules', 'data']);

const ALLOWED = new Set([
  'server/lib/mem0.mjs',
  // Checks the installed package itself and never builds a Memory.
  'server/test/patch-contract.test.mjs',
]);

// from 'mem0ai…' | import 'mem0ai…' | import('mem0ai…') | require('mem0ai…')
const IMPORT = /(?:\bfrom\s*|\bimport\s*\(?\s*|\brequire\s*\(\s*)['"`]mem0ai(?:\/[^'"`]*)?['"`]/;

function modules(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    if (entry.isDirectory()) return SKIPPED_DIRS.has(entry.name) ? [] : modules(join(dir, entry.name));
    return /\.(?:mjs|cjs|js)$/.test(entry.name) ? [join(dir, entry.name)] : [];
  });
}

test('no module loads mem0 except through lib/mem0.mjs', () => {
  const direct = ROOTS.flatMap(modules)
    .filter((file) => IMPORT.test(readFileSync(file, 'utf8')))
    .map((file) => relative(REPO, file).split(sep).join('/'))
    .filter((file) => !ALLOWED.has(file) && !file.endsWith('lint/mem0-one-importer.test.mjs'));
  assert.deepEqual(direct, [], 'import { Memory } from lib/mem0.mjs instead, so that mem0 loads with telemetry off');
});

test('the scan catches each way to load mem0 (positive control)', () => {
  for (const line of [
    "import { Memory } from 'mem0ai/oss';",
    "import 'mem0ai/oss';",
    "const { Memory } = await import('mem0ai/oss');",
    'const { MemoryClient } = require("mem0ai");',
  ]) assert.match(line, IMPORT);
  for (const line of [
    "import { Memory } from './lib/mem0.mjs';",
    "import { umGetAll } from './lib/mem0-read.mjs';",
    "import.meta.resolve('mem0ai/oss')",
  ]) assert.doesNotMatch(line, IMPORT);
});
