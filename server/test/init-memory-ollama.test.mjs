/**
 * The server's real boot path (initMemory) with Ollama embeddings. Only the network is
 * faked: mem0, its Ollama embedder and Qdrant client, umAdd and the stamp guard are the
 * real code, so this covers what the injected-stub tests in init-memory-stamp-guard
 * cannot see.
 *
 * Why this file exists: the guard took the expected vector size from the pricing table
 * alone, which has no Ollama models, so every Ollama boot ended in exit(1). CI missed it
 * because smoke.sh skipped its Ollama boot when no daemon was running.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { initMemory } from '../mem0-mcp-http.mjs';
import { _setLogStreamForTest } from '../lib/logger.mjs';
import { fakeOllama, fakeQdrant, useFakeNetwork } from './helpers/fake-ollama-qdrant.mjs';

/** Boots through initMemory() against the fakes; resolves to what the boot left behind. */
async function boot(t, { qdrant = fakeQdrant(), ollama, model }) {
  const network = useFakeNetwork(t, { ollama, qdrant, env: { UM_EMBEDDING_MODEL: model } });
  const exitMock = t.mock.method(process, 'exit', (code) => { throw new Error(`process.exit(${code})`); });
  // initMemory waits 2 s between its 30 tries; a boot that fails must not take a minute here.
  const realSetTimeout = globalThis.setTimeout;
  const timeoutMock = t.mock.method(globalThis, 'setTimeout',
    (fn, ms, ...args) => realSetTimeout(fn, ms === 2000 ? 0 : ms, ...args));
  try {
    const memory = await initMemory();
    const held = qdrant.collections.get('memories');
    const stamps = [...held.points.values()].filter((p) => p.payload.id === '_um_embedding_stamp');
    return { memory, qdrant, size: held.size, stamps: stamps.map((p) => p.payload.stamp) };
  } finally {
    network.restore();
    exitMock.mock.restore();
    timeoutMock.mock.restore();
  }
}

test('Ollama with the default model: the server boots and stamps the collection', async (t) => {
  const { memory, size, stamps } = await boot(t, {
    ollama: fakeOllama({ models: { 'nomic-embed-text': 768, llama3: 4096 } }),
  });
  assert.ok(memory);
  assert.equal(size, 768);
  assert.deepEqual(stamps, [{ provider: 'ollama', model: 'nomic-embed-text', dim: 768 }]);
});

test('a blank UM_EMBEDDING_MODEL means the default model on the write path too, not a model named ""', async (t) => {
  const { stamps } = await boot(t, {
    model: '',
    ollama: fakeOllama({ models: { 'nomic-embed-text': 768, llama3: 4096 } }),
  });
  assert.deepEqual(stamps, [{ provider: 'ollama', model: 'nomic-embed-text', dim: 768 }]);
});

test('Ollama with another model: the collection and the stamp take that model\'s own size', async (t) => {
  const { size, stamps } = await boot(t, {
    model: 'mxbai-embed-large',
    ollama: fakeOllama({ models: { 'mxbai-embed-large': 1024, llama3: 4096 } }),
  });
  assert.equal(size, 1024);
  assert.deepEqual(stamps, [{ provider: 'ollama', model: 'mxbai-embed-large', dim: 1024 }]);
});

test('Ollama with the default model not pulled yet: boot waits for the pull', async (t) => {
  const { stamps } = await boot(t, {
    ollama: fakeOllama({ models: { 'nomic-embed-text': 768, llama3: 4096 }, pulled: [] }),
  });
  assert.deepEqual(stamps, [{ provider: 'ollama', model: 'nomic-embed-text', dim: 768 }]);
});

test('Ollama restart on a stamped collection: boots again and leaves the one stamp alone', async (t) => {
  const ollama = fakeOllama({ models: { 'all-minilm': 384, llama3: 4096 } });
  const first = await boot(t, { model: 'all-minilm', ollama });
  const second = await boot(t, { model: 'all-minilm', ollama, qdrant: first.qdrant });
  assert.deepEqual(second.stamps, [{ provider: 'ollama', model: 'all-minilm', dim: 384 }]);
});

/** Boots a server that must refuse; resolves to its fatal log lines and how often it opened the collection. */
async function refusedBoot(t, { qdrant, ...opts }) {
  const lines = [];
  _setLogStreamForTest({ write: (s) => { lines.push(s); } });
  t.mock.method(console, 'error', () => {}); // mem0 prints the size error with its stack
  let opens = 0;
  const counted = {
    ...qdrant,
    handle: (method, pathname, body) => {
      if (method === 'PUT' && pathname === '/collections/memories') opens += 1;
      return qdrant.handle(method, pathname, body);
    },
  };
  try {
    await assert.rejects(() => boot(t, { ...opts, qdrant: counted }), /process\.exit\(1\)/);
  } finally {
    _setLogStreamForTest(null);
  }
  return { fatal: lines.map((l) => JSON.parse(l)).filter((l) => l.level === 'fatal'), opens };
}

test('switching to a model of another vector size: the boot stops at once and says to reindex', async (t) => {
  const ollama = fakeOllama({ models: { 'nomic-embed-text': 768, 'all-minilm': 384, llama3: 4096 } });
  const { qdrant } = await boot(t, { ollama });
  const { fatal, opens } = await refusedBoot(t, { ollama, qdrant, model: 'all-minilm' });
  assert.equal(fatal.length, 1);
  assert.equal(fatal[0].code, 'EMBEDDING_STAMP_MISMATCH');
  assert.match(fatal[0].msg, /nomic-embed-text dim=768.*all-minilm dim=384.*cli\/reindex\.mjs --confirm/);
  assert.ok(opens <= 2, `mem0 opens it once and retries once; waiting longer cannot change its size (${opens} tries)`);
});

test('a collection of another vector size that has no stamp: the boot says to reindex and stamps nothing', async (t) => {
  const ollama = fakeOllama({ models: { 'nomic-embed-text': 768, 'all-minilm': 384, llama3: 4096 } });
  const { qdrant } = await boot(t, { ollama });
  qdrant.collections.get('memories').points.clear();
  const { fatal } = await refusedBoot(t, { ollama, qdrant, model: 'all-minilm' });
  assert.equal(fatal.length, 1);
  assert.match(fatal[0].msg, /wrong vector size.*ollama\/all-minilm.*cli\/reindex\.mjs --confirm/);
  assert.equal(qdrant.collections.get('memories').points.size, 0);
});

test('Ollama down: no boot, no stamp, and the fatal line names the embedding model rather than Qdrant', async (t) => {
  const errors = [];
  t.mock.method(console, 'error', (...args) => errors.push(args.map(String).join(' ')));
  const qdrant = fakeQdrant();
  const down = async () => { throw new TypeError('fetch failed'); };
  await assert.rejects(() => boot(t, { ollama: down, qdrant }), /auto-detect embedding dimension/);
  assert.equal(qdrant.collections.has('memories'), false);
  const fatal = errors.filter((line) => line.includes('FATAL'));
  assert.equal(fatal.length, 1);
  assert.match(fatal[0], /embedding model unreachable after 30 attempts.*ollama.*fetch failed/i);
  assert.doesNotMatch(fatal[0], /qdrant/i);
});
