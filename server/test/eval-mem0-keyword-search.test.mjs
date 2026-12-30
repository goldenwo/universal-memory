/**
 * The check that a mem0 arm of an evaluation ran with mem0's keyword search, on a real Qdrant.
 * Gating: UM_QDRANT_INTEGRATION=1 (set by smoke.yml after qdrant is up).
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { assertMem0KeywordSearch, connectQdrant } from '../eval/lib/qdrant.mjs';

const skip = process.env.UM_QDRANT_INTEGRATION ? false : 'needs UM_QDRANT_INTEGRATION=1 and a Qdrant';
const plain = { vectors: { size: 2, distance: 'Cosine' } };
const asMem0Makes = { ...plain, sparse_vectors: { bm25: { modifier: 'idf' } } };
const both = { '': [1, 0], bm25: { indices: [7], values: [1] } };

async function check(t, config, vectors) {
  const { client } = await connectQdrant();
  const collection = `eval_keyword_${process.pid}`;
  await client.createCollection(collection, config);
  t.after(() => client.deleteCollection(collection));
  if (vectors.length) await client.upsert(collection, { wait: true, points: vectors.map((vector, i) => ({ id: i + 1, vector })) });
  await assertMem0KeywordSearch(client, collection);
}

test('passes when every point has the keyword vector', { skip }, (t) => check(t, asMem0Makes, [both, both]));

test('passes when mem0 found no fact to store', { skip }, (t) => check(t, asMem0Makes, []));

test('throws when a write in the middle went without the keyword vector', { skip }, async (t) => {
  await assert.rejects(check(t, asMem0Makes, [both, [1, 0], both]), /: 1 points have no bm25 vector/);
});

test('throws on a collection the evaluation created', { skip }, async (t) => {
  await assert.rejects(check(t, plain, [[1, 0], [0, 1]]), /: 2 points have no bm25 vector/);
});
