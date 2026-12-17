/**
 * cli/test/reindex-adapters.test.mjs — pins the #231 native-enumeration
 * conversion of the two reindex snapshot adapters (round-2 review fold:
 * the round-1 CRITICAL fix had zero coverage — createVaultAdapter was
 * untested repo-wide and reindex-phase2-3 stubs listFactIds wholesale,
 * bypassing the wrapper's own enumeration).
 *
 * Pins, per adapter:
 *   - the enumerator receives {userId} (mem0 3.x rejects the old shape);
 *   - every entry is seen, however many pages they take (a truncated
 *     snapshot is data loss on this delete-then-rewrite arc);
 *   - the projection/filter logic the phases depend on.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { createVaultAdapter, wrapOldMemoryForReindex } from '../reindex.mjs';
import { FULL_SCAN_LIMIT, umGetEvery } from '../../server/lib/mem0-read.mjs';

function enumeratorOf(items) {
  const calls = [];
  const listAll = async (mem, args) => { calls.push({ mem, args }); return { results: items }; };
  return { calls, listAll };
}

test('createVaultAdapter: readFact enumerates once and caches', async () => {
  const oldMemory = { tag: 'old' };
  const { calls, listAll } = enumeratorOf([
    { id: 'f1', memory: 'fact one', metadata: { lane: 'work' } },
    { id: 'f2', memory: 'fact two', metadata: {} },
  ]);
  const vault = await createVaultAdapter({ vaultDir: '/nowhere', oldMemory, userId: 'op', _listAll: listAll });

  const fact = await vault.readFact('f2');
  assert.deepEqual(fact, { id: 'f2', payload: { data: 'fact two' } });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].mem, oldMemory);
  assert.deepEqual(calls[0].args, { userId: 'op' });

  // Cache pin: a second fact-only read must NOT re-enumerate.
  await vault.readFact('f1');
  assert.equal(calls.length, 1);

  await assert.rejects(() => vault.readFact('missing-id'), /not found in oldMemory/);
});

test('createVaultAdapter: readFact gives back the payload exactly as Qdrant holds it, through the real projection', async () => {
  const payload = {
    data: 'a fact', hash: 'h', userId: 'op', createdAt: '2026-01-02T00:00:00.000Z', updatedAt: '2026-01-03T00:00:00.000Z',
    valid_from: '2026-01-02T00:00:00.000Z', project: 'p', lane: 'work', surfaces: ['mcp', 'claude-code'], projects: ['p'],
    dedupCount: 2, dedupVersion: 1, status: 'superseded', supersededBy: 'f9',
  };
  const client = { scroll: async () => ({ points: [{ id: 'f1', payload }] }) };
  const listAll = (mem, args) => umGetEvery(mem, args, { getClient: async () => client });
  const oldMemory = { config: { vectorStore: { config: { collectionName: 'c' } } } };
  const vault = await createVaultAdapter({ vaultDir: '/nowhere', oldMemory, userId: 'op', _listAll: listAll });
  assert.deepEqual(await vault.readFact('f1'), { id: 'f1', payload });
});

// Past the server's own single-page cap. A cut here would be data loss: what the snapshot misses is not rebuilt.
test('both adapters see every entry of an install that is larger than FULL_SCAN_LIMIT', async () => {
  const common = { hash: 'h', userId: 'op', createdAt: '2026-01-02T00:00:00.000Z', updatedAt: '2026-01-03T00:00:00.000Z' };
  const all = Array.from({ length: FULL_SCAN_LIMIT + 1 }, (_, i) => ({ id: `p${i}`, payload: { ...common, data: `fact ${i}` } }));
  const client = {
    scroll: async (name, { offset = 0, limit, filter }) => {
      assert.deepEqual(filter, { must: [{ key: 'userId', match: { value: 'op' } }] });
      const next = offset + limit;
      return { points: all.slice(offset, next), next_page_offset: next < all.length ? next : null };
    },
  };
  const memory = { config: { vectorStore: { config: { collectionName: 'c' } } } };
  const _listAll = (mem, args) => umGetEvery(mem, args, { getClient: async () => client });
  const ids = await wrapOldMemoryForReindex(memory, { userId: 'op', _listAll }).listFactIds();
  assert.equal(new Set(ids).size, all.length);
  const vault = await createVaultAdapter({ vaultDir: '/nowhere', oldMemory: memory, userId: 'op', _listAll });
  assert.deepEqual(await vault.readFact(all.at(-1).id), all.at(-1));
});

test('wrapOldMemoryForReindex.listFactIds: same enumeration contract; vault-backed entries excluded; other methods delegate', async () => {
  const target = { other: () => 'delegated' };
  // #362: metadata.id is what reindexDoc writes — the doc's frontmatter id (its filename stem),
  // never a vault path. The old fixture used path ids, a shape no writer produces, so every
  // real vault-backed point passed as a fact and a migration would have written each doc twice.
  const { calls, listAll } = enumeratorOf([
    { id: 'u1', metadata: { id: 's1', type: 'session_summary' } },  // vault-backed → excluded
    { id: 'u2', metadata: { id: 'gone-doc', type: 'note' } },       // its vault file is gone → kept
    { id: 'u3', metadata: {} },                                     // fact-only → kept
    { metadata: {} },                                               // id-less → skipped
  ]);
  const wrapped = wrapOldMemoryForReindex(target, { userId: 'op', _listAll: listAll });
  assert.deepEqual(await wrapped.listFactIds({ vaultIds: ['s1'] }), ['u2', 'u3']);
  assert.deepEqual(calls[0].args, { userId: 'op' });
  assert.equal(calls[0].mem, target);
  assert.equal(wrapped.other(), 'delegated');
});

test('wrapOldMemoryForReindex #362: a stored point, through the real projection, is recognised as vault-backed by its payload id', async () => {
  // Payloads as they sit in the live collection: a vault doc reindexDoc wrote (payload.id = the
  // frontmatter id) and a memory_add fact (no id). Only the Qdrant client is faked.
  const points = [
    { id: 'p-doc', payload: { id: 's1', type: 'session_summary', title: 'Session one', schema_version: 1, data: 'Session one\n\nWhat happened.', userId: 'op' } },
    { id: 'p-fact', payload: { data: 'a fact', userId: 'op' } },
  ];
  const client = { scroll: async () => ({ points }) };
  const memory = { config: { vectorStore: { config: { collectionName: 'memories' } } } };
  const wrapped = wrapOldMemoryForReindex(memory, {
    userId: 'op',
    _listAll: (mem, args) => umGetEvery(mem, args, { getClient: async () => client }),
  });
  assert.deepEqual(await wrapped.listFactIds({ vaultIds: ['s1'] }), ['p-fact']);
});
