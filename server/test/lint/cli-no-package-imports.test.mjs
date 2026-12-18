// server/test/lint/cli-no-package-imports.test.mjs — nothing in cli/ imports a package by name.
//
// A checkout has its packages in server/node_modules only, and Node looks for a package from the
// folder of the file that imports it, so `openai` imported in cli/ is not found. The tools take what
// they need from server/lib instead. The tests that run a tool as a child process notice a by-name
// import only where no node_modules sits above cli/: true in CI, not on every machine.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = fileURLToPath(new URL('../../../', import.meta.url));

// from 'x' | import 'x' | import('x') | require('x'), where x is neither node:… nor a path.
// Read line by line, with ' or " only (comments here quote paths in backticks after "from"), so a
// name in backticks, or on the line after `from`, is not seen.
const PACKAGE_IMPORT = /(?:\bfrom\s*|\bimport\s*\(?\s*|\brequire\s*\(\s*)['"](?!node:|\.{0,2}\/)[^'"]*['"]/;

function modules(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    if (entry.isDirectory()) return entry.name === 'node_modules' ? [] : modules(join(dir, entry.name));
    return /\.(?:mjs|cjs|js)$/.test(entry.name) ? [join(dir, entry.name)] : [];
  });
}

test('no module in cli/ imports a package by name', () => {
  const byName = modules(join(REPO, 'cli')).flatMap((file) =>
    readFileSync(file, 'utf8').split('\n')
      .filter((line) => PACKAGE_IMPORT.test(line))
      .map((line) => `${relative(REPO, file).split(sep).join('/')}: ${line.trim()}`));
  assert.deepEqual(byName, [], 'a package is found from server/ only: import it in a server/lib module and import that here');
});

test('the scan catches each way to import a package, and no other import (positive control)', () => {
  for (const line of [
    "import OpenAI from 'openai';",
    "import 'openai';",
    "const { default: OpenAI } = await import('openai');",
    "const { QdrantClient } = await import('@qdrant/js-client-rest');",
    'const yaml = require("yaml");',
    "import fs from 'fs';",
  ]) assert.match(line, PACKAGE_IMPORT);
  for (const line of [
    "import { promises as fs } from 'node:fs';",
    "import { embed } from '../server/lib/embed.mjs';",
    "const { createMemoryInstance } = await import('./reindex.mjs');",
    "import { tempDir } from '/abs/helpers/tmpdir.mjs';",
    "import.meta.resolve('openai')",
    ' * the unlink pattern from `server/lib/vault-write.mjs` keeps it atomic',
  ]) assert.doesNotMatch(line, PACKAGE_IMPORT);
});
