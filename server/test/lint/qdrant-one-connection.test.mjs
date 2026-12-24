// server/test/lint/qdrant-one-connection.test.mjs — nothing connects to Qdrant with a hand-written
// host and port.
//
// The password comes from lib/qdrant-connection.mjs. Code that puts host and port together itself
// works on a Qdrant without a password and fails on every install that has one, so CI, whose
// Qdrant has none, stays green. The evaluations and the live tests all did this until #461's
// password reached them.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = fileURLToPath(new URL('../../../', import.meta.url));
const ROOTS = [join(REPO, 'server'), join(REPO, 'cli')];
const SKIPPED_DIRS = new Set(['node_modules', 'data']);

const ALLOWED = new Set([
  // Builds its client from the settings mem0 was given, password included.
  'server/lib/qdrant-client-resolver.mjs',
  // Takes host, port and password from qdrantConnection().
  'server/eval/lib/qdrant.mjs',
  // Its Qdrant is a stub that has no password.
  'server/test/mem0-telemetry.test.mjs',
]);

const BY_HAND = [
  /new QdrantClient\(\s*\{\s*(?:host|port|url)\b/,
  /provider:\s*['"`]qdrant['"`],\s*config:\s*\{\s*(?:host|port|url)\b[^}]*\bcollectionName\b[^}]*\}/,
];
const byHand = (text) => BY_HAND.some((pattern) => pattern.test(text));

function modules(dir) {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    if (entry.isDirectory()) return SKIPPED_DIRS.has(entry.name) ? [] : modules(join(dir, entry.name));
    return entry.name.endsWith('.mjs') ? [join(dir, entry.name)] : [];
  });
}

test('every Qdrant connection comes from lib/qdrant-connection.mjs', () => {
  const found = ROOTS.flatMap(modules)
    .filter((file) => byHand(readFileSync(file, 'utf8')))
    .map((file) => relative(REPO, file).split(sep).join('/'))
    .filter((file) => !ALLOWED.has(file) && !file.endsWith('lint/qdrant-one-connection.test.mjs'));
  assert.deepEqual(found, [], 'use qdrantConnection() or qdrantStoreConfig(), in an evaluation connectQdrant()');
});

test('the scan catches the ways it was written before (positive control)', () => {
  for (const text of [
    'const client = new QdrantClient({ host, port });',
    "new QdrantClient({\n  host: process.env.QDRANT_HOST ?? 'localhost',\n  port: 6333,\n})",
    "vectorStore: { provider: 'qdrant', config: { host, port, collectionName } },",
    "provider: 'qdrant',\n  config: {\n    host: 'localhost',\n    port: 6333,\n    collectionName: 'memories',\n  },",
  ]) assert.ok(byHand(text), text);
  for (const text of [
    'new QdrantClient(qdrantConnection())',
    'new QdrantClient({ ...qdrantConnection(), checkCompatibility: false })',
    "provider: 'qdrant', config: await qdrantStoreConfig(env, collection)",
  ]) assert.ok(!byHand(text), text);
});
