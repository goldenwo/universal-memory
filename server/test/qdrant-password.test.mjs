/**
 * Qdrant's password (QDRANT__SERVICE__API_KEY) from the environment to the wire: the real boot and
 * the real read and write paths, against a Qdrant that refuses every request without it. mem0 and
 * UM each build clients of their own, so each could be the one that forgets it.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { initMemory } from '../mem0-mcp-http.mjs';
import { umAdd } from '../lib/add.mjs';
import { umGetAll } from '../lib/mem0-read.mjs';
import { qdrantConnection, qdrantStoreConfig } from '../lib/qdrant-connection.mjs';
import { fakeOllama, fakeQdrant, useFakeNetwork } from './helpers/fake-ollama-qdrant.mjs';

const PASSWORD = 'a-password-for-this-test';

/** Boots, saves one fact and lists it back; resolves to the listing, what Qdrant was sent and what was printed. */
async function bootAndUse(t, { qdrant, password }) {
  const network = useFakeNetwork(t, {
    qdrant,
    ollama: fakeOllama({ models: { 'nomic-embed-text': 768, llama3: 4096 } }),
    env: { QDRANT__SERVICE__API_KEY: password },
  });
  const printed = [];
  const mocks = ['log', 'warn', 'error'].map((m) => t.mock.method(console, m, (...a) => { printed.push(a.join(' ')); }));
  mocks.push(t.mock.method(process, 'exit', (code) => { throw new Error(`process.exit(${code})`); }));
  // initMemory waits 2 s between its 30 tries.
  const realSetTimeout = globalThis.setTimeout;
  mocks.push(t.mock.method(globalThis, 'setTimeout', (fn, ms, ...args) => realSetTimeout(fn, ms === 2000 ? 0 : ms, ...args)));
  try {
    const memory = await initMemory();
    await umAdd({ memory, text: 'the kettle is blue', userId: 'u', infer: false });
    return { listed: await umGetAll(memory, { userId: 'u' }), passwords: network.passwords, printed };
  } finally {
    network.restore();
    for (const m of mocks) m.mock.restore();
  }
}

test('with a password: the server boots, writes and reads, and sends it on every request', async (t) => {
  const { listed, passwords, printed } = await bootAndUse(t, { qdrant: fakeQdrant({ password: PASSWORD }), password: PASSWORD });
  assert.match(JSON.stringify(listed), /the kettle is blue/);
  assert.ok(passwords.length > 5, `only ${passwords.length} requests reached Qdrant`);
  assert.deepEqual([...new Set(passwords)], [PASSWORD]);
  // The client's own apiKey option prints "Api key is used with unsecure connection." per client.
  assert.doesNotMatch(printed.join('\n'), /unsecure|a-password/i);
});

test('without one: a Qdrant that wants a password is a boot failure that says so', async (t) => {
  await assert.rejects(bootAndUse(t, { qdrant: fakeQdrant({ password: PASSWORD }) }), /Unauthorized/);
});

test('without one: a Qdrant with no password works as before, and is sent none', async (t) => {
  const { listed, passwords } = await bootAndUse(t, { qdrant: fakeQdrant() });
  assert.match(JSON.stringify(listed), /the kettle is blue/);
  assert.deepEqual([...new Set(passwords)], [null]);
});

test('qdrantConnection: an unset or empty password adds nothing to the client options', async () => {
  const plain = { host: 'q', port: 6333 };
  for (const env of [{ QDRANT_HOST: 'q' }, { QDRANT_HOST: 'q', QDRANT__SERVICE__API_KEY: '' }]) {
    assert.deepEqual(qdrantConnection(env), plain);
    assert.deepEqual(await qdrantStoreConfig(env, 'c'), { ...plain, collectionName: 'c' });
  }
});
