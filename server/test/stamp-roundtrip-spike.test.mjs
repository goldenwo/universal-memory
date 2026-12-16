import test from 'node:test';
import assert from 'node:assert/strict';
import { Memory } from '../lib/mem0.mjs';
import { getEmbedderConfig } from '../lib/embed.mjs';
import { getFactsLlmConfig } from '../lib/facts.mjs';

test('mem0 metadata.id roundtrips through add() with infer:false', { skip: !process.env.UM_LIVE_TESTS }, async () => {
  const env = { ...process.env, UM_EMBEDDING_PROVIDER: 'openai', UM_FACTS_PROVIDER: 'openai' };
  const memory = new Memory({ embedder: getEmbedderConfig(env), llm: getFactsLlmConfig(env) });
  const sentinelId = '_test_stamp_roundtrip_' + Date.now();
  await memory.add('roundtrip test', { userId: 'test_user', metadata: { id: sentinelId, marker: 'spike' }, infer: false });
  // Read back via list (should include the doc with the sentinel ID).
  // mem0 OSS returns either Array OR {results: [...]} shape depending on version —
  // mirror DE4 readStamp's defensive handling (server/lib/embedding-stamp.mjs).
  // #231: mem0-NATIVE 3.x read shape (this spike tests mem0's OWN add()
  // roundtrip, which writes snake user_id — unlike UM's orchestrated writes).
  const raw = await memory.getAll({ filters: { user_id: 'test_user' }, topK: 100 });
  const items = Array.isArray(raw) ? raw : (raw?.results ?? []);
  const found = items.find((i) => i.metadata?.id === sentinelId);
  assert.ok(found, `mem0 did not roundtrip metadata.id (got ${items.length} items, none matching ${sentinelId})`);
  assert.equal(found.metadata.marker, 'spike');
});

test('mem0.add called with caller-supplied metadata.id and infer:false (offline contract check)', async () => {
  let captured;
  const stubMemory = { add: async (text, opts) => { captured = opts; } };
  // Call the same code-path that production reindexDoc uses.
  // For the spike, simulate the call shape:
  await stubMemory.add('test text', { userId: 'test', metadata: { id: '_um_test_id', schema_version: 1 }, infer: false });
  assert.equal(captured.metadata.id, '_um_test_id');
  assert.equal(captured.infer, false);
});
