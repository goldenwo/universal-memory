// server/test/qdrant-start.test.mjs — bin/qdrant-start.sh, which converts a memory store that
// Qdrant 1.17 or older wrote before a newer Qdrant opens it.
//
// Both Qdrants are small stand-ins here, so that every failure can be staged. The real programs
// and a real old store run in qdrant-upgrade.integration.test.mjs.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { fileURLToPath } from 'node:url';
import { tempDir } from './helpers/tmpdir.mjs';

const SCRIPT = fileURLToPath(new URL('../bin/qdrant-start.sh', import.meta.url));
// It runs in a Linux container only, and uses GNU find and cp.
const options = { skip: process.platform !== 'linux' && 'bin/qdrant-start.sh runs on Linux only' };

const SEGMENT = 'memories/0/segments/s1';
const INDEX = `${SEGMENT}/payload_index`;

function write(root, files) {
  for (const [name, text] of Object.entries(files)) {
    const file = path.join(root, name);
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, text);
  }
}

function program(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, text, { mode: 0o755 });
}

/** Every file below `root` with its content, except what `skip` matches. */
function filesOf(root, skip = /^$/) {
  const all = fs.readdirSync(root, { recursive: true, withFileTypes: true }).filter((e) => e.isFile());
  return Object.fromEntries(all.map((e) => path.relative(root, path.join(e.parentPath, e.name))).sort()
    .filter((name) => !skip.test(name)).map((name) => [name, fs.readFileSync(path.join(root, name), 'utf8')]));
}

const OLD = {
  'memories/config.json': '{}',
  'memories/0/wal/open-1': 'write log',
  [`${SEGMENT}/segment.json`]: 'entries: old format',
  [`${SEGMENT}/CURRENT`]: 'MANIFEST-000005',
  [`${SEGMENT}/MANIFEST-000005`]: 'm',
  [`${SEGMENT}/000009.sst`]: 'rocksdb',
  [`${INDEX}/config.json`]: '{}',
  [`${INDEX}/broken-map/data`]: 'broken index',
};

const NEW = {
  'memories/config.json': '{}',
  'memories/0/wal/open-1': 'write log',
  [`${SEGMENT}/segment.json`]: 'entries: new format',
  [`${INDEX}/config.json`]: '{"storage_type":"gridstore"}',
};

const inside = (dir, files) => Object.fromEntries(Object.entries(files).map(([name, text]) => [`${dir}/${name}`, text]));
const REST = { 'raft_state.json': 'raft', 'aliases/data.json': '{}' };
const OLD_STORE = { ...REST, ...inside('collections', OLD) };
const NEW_STORE = { ...REST, ...inside('collections', NEW) };

// What 1.17 does with a store, as measured: opening it rewrites CURRENT, and the entries are
// converted on the first start. Indexes that are not there are made in RocksDB, and converted on
// the start after that. Emptied RocksDB files stay. It does not start with a broken index, and in
// recovery mode it starts without opening the store.
const fake117 = (log, does) => `#!${process.execPath}
const fs = require('node:fs'), path = require('node:path');
if (process.argv[2] === '--version') process.exit('${does}' === 'does not run' ? 134 : 0);
const seg = path.join(process.env.QDRANT__STORAGE__STORAGE_PATH, 'collections/${SEGMENT}'), index = path.join(seg, 'payload_index');
fs.appendFileSync('${log}', 'ran 1.17 on ' + process.env.QDRANT__SERVICE__HOST + '\\n');
if ('${does}' === 'fails' || fs.existsSync(path.join(index, 'broken-map'))) { console.error('PANIC in 1.17'); process.exit(101); }
if ('${does}' !== 'skips' && !process.env.QDRANT__STORAGE__RECOVERY_MODE) {
  fs.writeFileSync(path.join(seg, 'CURRENT'), 'MANIFEST-000006');
  fs.writeFileSync(path.join(seg, 'segment.json'), 'entries: new format');
  fs.rmSync(path.join(seg, '000009.sst'), { force: true });
  const second = fs.existsSync(path.join(index, 'CURRENT'));
  fs.writeFileSync(path.join(index, 'CURRENT'), 'MANIFEST-000001');
  fs.writeFileSync(path.join(index, 'config.json'), JSON.stringify({ storage_type: second && '${does}' !== 'stuck' ? 'gridstore' : 'rocks_db' }));
}
if ('${does}' === 'hangs') setTimeout(() => process.exit(1), 3_000);
else require('node:net').createServer((s) => s.destroy()).listen(Number(process.env.QDRANT__SERVICE__HTTP_PORT), process.env.QDRANT__SERVICE__HOST);
if ('${does}' !== 'dies at once') process.on('SIGTERM', () => process.exit(0));
`;

async function freePort() {
  const server = net.createServer().listen(0, '127.0.0.1');
  await new Promise((resolve) => server.once('listening', resolve));
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  return port;
}

/** A container's worth of files: the image's folder, the converter's folder and a store. */
function container(files, { version = '1.19.2', official = true, does = 'converts' } = {}) {
  const root = tempDir('um-qdrant-start-');
  const at = (name) => path.join(root, name);
  for (const dir of ['image/config', 'path', 'converter', 'store']) fs.mkdirSync(at(dir), { recursive: true });
  write(at('store'), files);
  program(at(official ? 'image/qdrant' : 'path/qdrant'), `#!/bin/sh\nif [ "$1" = --version ]; then echo "qdrant ${version}"; else echo "started ${version} $*" >> "$TEST_LOG"; fi\n`);
  if (official) program(at('image/entrypoint.sh'), '#!/bin/sh\necho "by entrypoint.sh" >> "$TEST_LOG"\nexec ./qdrant\n');
  if (does !== 'is missing') {
    program(at('converter/ld-linux-test.so.1'), '#!/bin/sh\nshift 2\nexec "$@"\n');
    program(at('converter/qdrant'), fake117(at('log'), does));
  }
  if (does === 'has no room') program(at('path/df'), '#!/bin/sh\nprintf "Avail\\n0\\n"\n');
  program(at('path/sleep'), '#!/bin/sh\n[ "$1" != 60 ] || { echo "paused" >> "$TEST_LOG"; exit; }\nexec /bin/sleep 0.05\n');
  return {
    at,
    store: at('store'),
    /** Starts it and waits for the end. `during` gets the process once 1.17 runs. */
    async start({ env = {}, command = [], during, keepLog } = {}) {
      if (!keepLog) fs.rmSync(at('log'), { force: true });
      const run = spawn('bash', [SCRIPT, at('converter'), ...command], {
        cwd: at('image'), stdio: ['ignore', 'ignore', 'pipe'], timeout: 30_000,
        env: {
          ...process.env, PATH: `${at('path')}:${process.env.PATH}`, TEST_LOG: at('log'),
          QDRANT__STORAGE__STORAGE_PATH: at('store'), QDRANT__SERVICE__HTTP_PORT: String(await freePort()), ...env,
        },
      });
      let said = '';
      run.stderr.on('data', (text) => { said += text; });
      const end = once(run, 'exit');
      if (during) {
        while (!this.did().length && run.exitCode === null) await new Promise((resolve) => setTimeout(resolve, 20));
        await during(run);
      }
      const [status] = await end;
      return { status, said, did: this.did() };
    },
    did: () => (fs.existsSync(at('log')) ? fs.readFileSync(at('log'), 'utf8').trim().split('\n').map((l) => l.trim()) : []),
    kept: () => fs.readdirSync(at('store')).filter((name) => name.startsWith('before-1.18-')),
    now: () => filesOf(at('store'), /^before-1\.18-/),
  };
}

const RUNS = ['ran 1.17 on 127.0.0.1', 'ran 1.17 on 127.0.0.1'];
const STARTS = ['by entrypoint.sh', 'started 1.19.2'];

function assertConverted(c, what) {
  assert.deepEqual(c.now(), NEW_STORE, what);
  assert.equal(c.kept().length, 1, what);
  assert.deepEqual(filesOf(path.join(c.store, c.kept()[0])), OLD, what);
}

test('an old store is converted before the new Qdrant starts, and is kept unchanged', options, async () => {
  const c = container(OLD_STORE);
  const first = await c.start();
  assert.equal(first.status, 0, first.said);
  assert.deepEqual(first.did, [...RUNS, ...STARTS]);
  assertConverted(c);
  assert.match(first.said, new RegExp(`The old store is ${c.kept()[0]}`));

  assert.deepEqual((await c.start()).did, STARTS, 'the second start must not convert again');
  assertConverted(c);
});

test('a store without RocksDB files is left alone', options, async () => {
  for (const [what, files] of [['new', NEW_STORE], ['empty', {}]]) {
    const c = container(files);
    assert.deepEqual((await c.start()).did, STARTS, what);
    assert.deepEqual(c.now(), files, what);
    assert.deepEqual(c.kept(), [], what);
  }
});

test('an own Qdrant that still reads the old format gets its store as it is', options, async () => {
  for (const version of ['1.7.3', '1.17.1']) {
    const c = container(OLD_STORE, { version });
    assert.deepEqual((await c.start()).did, ['by entrypoint.sh', `started ${version}`]);
    assert.deepEqual(filesOf(c.store), OLD_STORE);
  }
});

test('a Qdrant that does not tell its version does not get an old store', options, async () => {
  const c = container(OLD_STORE, { version: 'dev' });
  const run = await c.start();
  assert.notEqual(run.status, 0);
  assert.deepEqual(run.did, []);
  assert.deepEqual(filesOf(c.store), OLD_STORE);
});

test('an image that has only the program, on the PATH, works too', options, async () => {
  const c = container(OLD_STORE, { official: false });
  assert.deepEqual((await c.start()).did, [...RUNS, 'started 1.19.2']);
  assertConverted(c);
});

test('the store is found wherever the settings put it', options, async () => {
  const none = { QDRANT__STORAGE__STORAGE_PATH: '' };
  const yaml = 'storage:\n  # my folder\n  storage_path: "../store" # here\n';
  for (const [what, files, start] of [
    ['a relative path', {}, { env: { QDRANT__STORAGE__STORAGE_PATH: '../store' } }],
    ['the config of the run mode', { 'config/config.yaml': 'storage:\n  storage_path: ./storage\n', 'config/production.yaml': yaml }, { env: { ...none, RUN_MODE: 'production' } }],
    ['the local config', { 'config/config.yaml': 'storage:\n  storage_path: ./storage\n', 'config/local.yaml': yaml }, { env: none }],
    ['a config named in the command', { 'mine.yaml': yaml }, { env: none, command: ['./qdrant', '--config-path', 'mine.yaml'] }],
  ]) {
    const c = container(OLD_STORE);
    write(c.at('image'), files);
    const run = await c.start(start);
    assert.deepEqual(run.did.slice(0, 2), RUNS, what);
    assert.equal(run.did.at(-1), start.command ? 'started 1.19.2 --config-path mine.yaml' : 'started 1.19.2', what);
    assertConverted(c, what);
  }
});

test('with a command it converts and then runs that, as install.sh does before it replaces Qdrant', options, async () => {
  const c = container(OLD_STORE);
  const run = await c.start({ command: ['true'] });
  assert.equal(run.status, 0, run.said);
  assert.deepEqual(run.did, RUNS);
  assertConverted(c);
});

test('settings that make Qdrant start without its store do not reach 1.17', options, async () => {
  const c = container(OLD_STORE);
  await c.start({ env: { QDRANT__STORAGE__RECOVERY_MODE: 'out of memory' } });
  assertConverted(c);
});

test('1.17 ending at once on the signal to stop is no failure', options, async () => {
  const c = container(OLD_STORE, { does: 'dies at once' });
  assert.deepEqual((await c.start()).did, [...RUNS, ...STARTS]);
  assertConverted(c);
});

test('a conversion that fails leaves the store as it was and starts nothing', options, async () => {
  const [ran] = RUNS;
  for (const [does, did] of [['fails', [ran]], ['skips', [ran, ran]], ['stuck', [ran, ran]], ['is missing', []], ['does not run', []], ['has no room', []]]) {
    const c = container(OLD_STORE, { does });
    // As a service it pauses, because Docker starts it again at once. install.sh gives a command.
    for (const [command, pause] of [[[], ['paused']], [['touch', 'started'], []]]) {
      const run = await c.start({ command });
      assert.notEqual(run.status, 0, does);
      assert.deepEqual(run.did, [...did, ...pause], `1.17 ${does}: Qdrant must not open the old store`);
      assert.equal(fs.existsSync(c.at('image/started')), false, does);
      assert.match(run.said, /The memory store was not changed/, does); // install.sh looks for this
      assert.deepEqual(filesOf(c.store), OLD_STORE, does);
    }
  }
});

test('a signal ends the conversion at once and leaves the store as it was', options, async () => {
  for (const signal of ['SIGINT', 'SIGTERM']) {
    const c = container(OLD_STORE, { does: 'hangs' });
    const run = await c.start({ during: (process) => process.kill(signal) });
    assert.equal(run.status, 130, signal);
    assert.deepEqual(run.did, RUNS.slice(1), signal);
    assert.match(run.said, /The memory store was not changed/, signal);
    assert.deepEqual(filesOf(c.store), OLD_STORE, signal);
  }
});

test('of two starts at once, the second waits and finds the store converted', options, async () => {
  const c = container(OLD_STORE);
  let second;
  const first = await c.start({ during: () => { second = c.start({ keepLog: true }); } });
  assert.equal(first.status, 0, first.said);
  const { status, said } = await second;
  assert.equal(status, 0, said);
  assert.match(said, /Another start is working on this memory store/);
  assert.deepEqual(c.did().filter((line) => line.startsWith('ran')), RUNS);
  assertConverted(c);
});

test('a file system without locks is no reason not to start', options, async () => {
  const c = container(OLD_STORE);
  program(c.at('path/flock'), '#!/bin/sh\nexit 71\n');
  const run = await c.start();
  assert.equal(run.status, 0, run.said);
  assertConverted(c);
});

test('a start after an interruption begins again or finishes, wherever it stopped', options, async () => {
  const kept = inside('before-1.18-20270101T000000Z', OLD);
  for (const [what, files, did] of [
    ['while converting', { ...OLD_STORE, ...inside('.converting/store/collections', { [`${SEGMENT}/segment.json`]: 'half' }) }, [...RUNS, ...STARTS]],
    ['before the old store moved', { ...OLD_STORE, ...inside('.converted', NEW) }, [...RUNS, ...STARTS]],
    ['after the old store moved', { ...REST, ...kept, ...inside('.converted', NEW), '.converting/run/x': '' }, STARTS],
    ['after the new store moved', { ...NEW_STORE, ...kept, '.converting/run/x': '' }, STARTS],
  ]) {
    const c = container(files);
    assert.deepEqual((await c.start()).did, did, what);
    assertConverted(c, what);
  }
});

test('an old store that was put back is converted again, next to what was kept before', options, async () => {
  const c = container({ ...OLD_STORE, 'before-1.18-20270101T000000Z/raft_state.json': 'kept earlier' });
  assert.deepEqual((await c.start()).did, [...RUNS, ...STARTS]);
  assert.deepEqual(c.now(), NEW_STORE);
  assert.equal(c.kept().length, 2);
  assert.equal(fs.readFileSync(path.join(c.store, 'before-1.18-20270101T000000Z/raft_state.json'), 'utf8'), 'kept earlier');
});
