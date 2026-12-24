// server/test/qdrant-upgrade.integration.test.mjs — a store that an old Qdrant wrote, opened
// through docker-compose.yml. Every entry must read the same as before.
//
// Runs real containers, so it is off unless UM_QDRANT_UPGRADE_INTEGRATION=1. CI runs it (deps-guard
// in smoke.yml). It has a compose project, a folder and a port of its own and touches no other stack:
//   UM_QDRANT_UPGRADE_INTEGRATION=1 node --test test/qdrant-upgrade.integration.test.mjs
// bin/qdrant-start.sh's own cases, failures and interruptions included, are in qdrant-start.test.mjs.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { tempDir } from './helpers/tmpdir.mjs';

const SKIP = !process.env.UM_QDRANT_UPGRADE_INTEGRATION && 'set UM_QDRANT_UPGRADE_INTEGRATION=1 (starts containers)';
const SERVER_DIR = fileURLToPath(new URL('../', import.meta.url));
const BUNDLED = fs.readFileSync(path.join(SERVER_DIR, 'docker-compose.yml'), 'utf8').match(/image: (qdrant\/qdrant:v1\.(?!17\.)\S+)/)[1];
const DIM = 1536;
const ENTRIES = 2000;

const docker = (args, opts) => execFileSync('docker', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], ...opts });
const digest = (value) => createHash('sha256').update(JSON.stringify(value)).digest('hex');
const sorted = (o) => (Array.isArray(o) ? o.map(sorted) : o && typeof o === 'object' ? Object.fromEntries(Object.keys(o).sort().map((k) => [k, sorted(o[k])])) : o);

async function freePort() {
  const server = net.createServer().listen(0, '127.0.0.1');
  await new Promise((resolve) => server.once('listening', resolve));
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  return port;
}

function client(port) {
  const call = async (method, route, body) => {
    const res = await fetch(`http://127.0.0.1:${port}${route}`, { method, headers: { 'content-type': 'application/json' }, body: body && JSON.stringify(body) });
    const text = await res.text();
    assert.ok(res.ok, `${method} ${route}: ${res.status} ${text.slice(0, 300)}`);
    return JSON.parse(text).result;
  };
  return {
    call,
    async ready(logs) {
      for (let i = 0; i < 240; i++) {
        try { if ((await fetch(`http://127.0.0.1:${port}/readyz`)).ok) return; } catch { /* not yet */ }
        await new Promise((resolve) => setTimeout(resolve, 500));
      }
      assert.fail(`Qdrant did not start:\n${logs()}`);
    },
    /** id -> digest of the payload, and the vector, for every entry. */
    async entries() {
      const all = {};
      let offset;
      do {
        const page = await call('POST', '/collections/memories/points/scroll', { limit: 500, offset, with_payload: true, with_vector: true });
        for (const p of page.points) all[p.id] = { payload: digest(sorted(p.payload)), vector: p.vector };
        offset = page.next_page_offset;
      } while (offset != null);
      return all;
    },
    count: async (key, value) => (await call('POST', '/collections/memories/points/count', { exact: true, filter: { must: [{ key, match: { value } }] } })).count,
  };
}

const uuid = (i) => digest(`entry ${i}`).replace(/^(.{8})(.{4}).(.{3}).(.{3})(.{12}).*/, '$1-$2-4$3-8$4-$5');
let seed = 7;
const random = () => ((seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) / 2 ** 32);
const entry = (i) => ({
  id: uuid(i),
  vector: Array.from({ length: DIM }, () => random() - 0.5),
  payload: { userId: 'u1', data: `Fact ${i}, naïve café ✓`, hash: digest(i), lane: ['work', 'home'][i % 2], nested: { list: [i, null] } },
});

/** Fills a store the way the memory server does: writes, changes, deletes, and writes nobody waits for. */
async function fill(q, saved) {
  await q.call('PUT', '/collections/memories', { vectors: { size: DIM, distance: 'Cosine' } });
  await q.call('PUT', '/collections/untouched', { vectors: { size: 4, distance: 'Cosine' } });
  for (const field of ['userId', 'lane', 'hash']) await q.call('PUT', '/collections/memories/index?wait=true', { field_name: field, field_schema: 'keyword' });
  for (let i = 0; i < ENTRIES; i += 250) await q.call('PUT', '/collections/memories/points?wait=true', { points: Array.from({ length: 250 }, (_, k) => entry(i + k)) });
  await q.call('POST', '/collections/memories/points/payload?wait=true', { points: [1, 2, 3].map(uuid), payload: { changed: true } });
  await q.call('POST', '/collections/memories/points/delete?wait=true', { points: [10, 20, 30].map(uuid) });
  // Until Qdrant has saved, which it does every few seconds, its write log alone would bring every
  // entry back, whatever became of the stored data.
  for (let i = 0; !saved(); i++) {
    assert.ok(i < 60, 'Qdrant did not save within 60 s');
    await new Promise((resolve) => setTimeout(resolve, 1000));
  }
  await q.call('PUT', '/collections/memories/points?wait=false', { points: Array.from({ length: 40 }, (_, k) => entry(ENTRIES + k)) });
}

/** A compose stack of its own around the real docker-compose.yml. Returns helpers for its qdrant. */
async function stack(t) {
  const dir = tempDir('um-qdrant-upgrade-');
  const project = path.basename(dir).toLowerCase();
  const port = await freePort();
  fs.mkdirSync(path.join(dir, 'bin'));
  fs.mkdirSync(path.join(dir, 'data/qdrant'), { recursive: true });
  for (const file of ['docker-compose.yml', 'bin/qdrant-start.sh']) fs.copyFileSync(path.join(SERVER_DIR, file), path.join(dir, file));
  fs.writeFileSync(path.join(dir, '.env'), `UM_VAULT_DIR=${dir}\nUM_QDRANT_PORT=127.0.0.1:${port}\n`);
  // The caller's own settings must not reach this stack.
  const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !/^(UM_|QDRANT_|COMPOSE_)/.test(k)));
  const compose = (...args) => docker(['compose', '-p', project, '-f', path.join(dir, 'docker-compose.yml'), ...args], { env });
  const old = `${project}-old`;
  t.after(() => {
    try { docker(['rm', '-f', old]); } catch { /* not there */ }
    // Qdrant writes as root; hand the files back so that the folder can be removed.
    if (process.getuid) compose('run', '--rm', '--no-deps', '-T', '--entrypoint', 'chown', 'qdrant', '-R', `${process.getuid()}:${process.getgid()}`, '/qdrant/storage');
    compose('down', '-v');
  });
  return {
    dir, compose, q: client(port),
    /** Has Qdrant saved most of what fill() wrote? From its first save on, it says how far it is in this file. */
    saved() {
      const file = path.join(dir, 'data/qdrant/collections/memories/0/wal/first-index');
      return fs.existsSync(file) && JSON.parse(fs.readFileSync(file, 'utf8')).ack_index >= 10;
    },
    logs: () => compose('logs', '--tail', '40', 'qdrant'),
    /** Runs `use` against a plain container of `image` on this stack's store, then stops it. */
    async withImage(image, use, { collections } = {}) {
      const store = path.join(dir, 'data/qdrant');
      const mounts = ['-v', `${store}:/qdrant/storage`, ...(collections ? ['-v', `${path.join(store, collections)}:/qdrant/storage/collections`] : [])];
      docker(['run', '-d', '--name', old, '-p', `127.0.0.1:${port}:6333`, '-e', 'QDRANT__TELEMETRY_DISABLED=true', ...mounts, image]);
      const q = client(port);
      await q.ready(() => docker(['logs', '--tail', '40', old]));
      const result = await use(q);
      docker(['stop', old]);
      docker(['rm', old]);
      return result;
    },
  };
}

const COUNTS = [['lane', 'work'], ['lane', 'home'], ['userId', 'u1']];
const read = async (q) => ({ entries: await q.entries(), counts: await Promise.all(COUNTS.map(([k, v]) => q.count(k, v))) });

function assertSame(now, before) {
  const ids = Object.keys(before.entries);
  const both = ids.filter((id) => id in now.entries);
  // Qdrant scales vectors to length 1 when it stores them, and again when it replays its write log.
  // Versions round the last digit differently.
  const moved = (id) => Math.max(...before.entries[id].vector.map((x, i) => Math.abs(x - now.entries[id].vector[i])));
  assert.deepEqual({
    missing: ids.length - both.length,
    added: Object.keys(now.entries).length - both.length,
    otherPayload: both.filter((id) => now.entries[id].payload !== before.entries[id].payload).length,
    otherVector: both.filter((id) => !(moved(id) < 1e-6)).length,
    counts: now.counts,
  }, { missing: 0, added: 0, otherPayload: 0, otherVector: 0, counts: before.counts });
}

// The second is what v1.33.0 made of older stores: 1.17.1 converts most of one, and leaves RocksDB files.
for (const versions of [['1.13.0'], ['1.13.0', '1.17.1']]) test(`every entry of a store from ${versions.join(', then ')} is there after the upgrade, and the old store is kept`, { skip: SKIP, timeout: 240_000 }, async (t) => {
  const s = await stack(t);
  let before;
  for (const version of versions) before = await s.withImage(`qdrant/qdrant:v${version}`, async (q) => { if (!before) await fill(q, s.saved); return read(q); });
  assert.equal(Object.keys(before.entries).length, ENTRIES - 3 + 40);

  s.compose('up', '-d', 'qdrant');
  await s.q.ready(s.logs);
  assertSame(await read(s.q), before);
  await s.q.call('PUT', '/collections/memories/points?wait=true', { points: [entry(ENTRIES + 100)] });

  // A second `up` and a restart find nothing to convert.
  s.compose('up', '-d', 'qdrant');
  s.compose('restart', 'qdrant');
  await s.q.ready(s.logs);
  assert.equal(Object.keys(await s.q.entries()).length, ENTRIES - 3 + 40 + 1);
  const kept = fs.readdirSync(path.join(s.dir, 'data/qdrant')).filter((name) => name.startsWith('before-1.18-'));
  assert.equal(kept.length, 1);

  // The way back, as README.md has it: the old collections folder in place of the new one. To the
  // version that wrote it, and not further: v1.32.2, with 1.13.0, cannot use what v1.33.0 made.
  s.compose('stop', 'qdrant');
  assertSame(await s.withImage(`qdrant/qdrant:v${versions.at(-1)}`, read, { collections: kept[0] }), before);
  if (versions.length > 1) {
    const left = await s.withImage('qdrant/qdrant:v1.13.0', (q) => q.entries(), { collections: kept[0] });
    assert.ok(Object.keys(left).length < ENTRIES, 'v1.32.2 can use it after all: README.md, "Crossing v1.33.0", says no');
  }
});

test('a store from 1.17.1 needs no conversion', { skip: SKIP, timeout: 240_000 }, async (t) => {
  const s = await stack(t);
  const before = await s.withImage('qdrant/qdrant:v1.17.1', async (q) => { await fill(q, s.saved); return read(q); });
  s.compose('up', '-d', 'qdrant');
  await s.q.ready(s.logs);
  assertSame(await read(s.q), before);
  assert.deepEqual(fs.readdirSync(path.join(s.dir, 'data/qdrant')).filter((name) => name.startsWith('before-')), []);
});

test('control: without the conversion the bundled version loses entries of a 1.13.0 store', { skip: SKIP, timeout: 240_000 }, async (t) => {
  // If this fails, either this test can no longer see a loss, or Qdrant reads the old format again.
  const s = await stack(t);
  await s.withImage('qdrant/qdrant:v1.13.0', (q) => fill(q, s.saved));
  const left = await s.withImage(BUNDLED, (q) => q.entries());
  assert.ok(Object.keys(left).length < ENTRIES, `all ${Object.keys(left).length} entries are there`);
});
