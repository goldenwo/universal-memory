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
fs.writeFileSync('${log}.pid', String(process.pid));
if (!process.env.QDRANT__SERVICE__API_KEY || process.env.QDRANT__SERVICE__ENABLE_CORS !== 'false') { console.error('1.17 is open to others'); process.exit(3); }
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
if ('${does}' !== 'dies at once') process.on('SIGTERM', () => ('${does}' === 'aborts at the end' ? process.abort() : process.exit('${does}' === 'crashes at the end' ? 101 : 0)));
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
  program(at('path/sleep'), '#!/bin/sh\n[ "$1" != 60 ] || { echo "paused" >> "$TEST_LOG"; exit; }\nexec /bin/sleep 0.05\n');
  return {
    at,
    store: at('store'),
    /** Has `tool` do `first`, a line of shell with its arguments in "$@", before it does its work. */
    before: (tool, first) => program(at(`path/${tool}`), `#!/bin/sh\n${first}\nPATH="\${PATH#*:}"\nexec ${tool} "$@"\n`),
    /** Starts it and waits for the end. `during` gets the process once the log has a line. */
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

test('an own Qdrant from 1.18 on, the first without the old format, gets it converted', options, async () => {
  const c = container(OLD_STORE, { version: '1.18.0' });
  assert.deepEqual((await c.start()).did, [...RUNS, 'by entrypoint.sh', 'started 1.18.0']);
  assertConverted(c);
});

test('a Qdrant that does not tell its version does not get an old store', options, async () => {
  const c = container(OLD_STORE, { version: 'dev' });
  const run = await c.start();
  assert.notEqual(run.status, 0);
  assert.deepEqual(run.did, ['paused']);
  assert.match(run.said, /The memory store was not changed/);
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

test('1.17 ending at once on the signal to stop, or aborting while it stops, is no failure', options, async () => {
  for (const does of ['dies at once', 'aborts at the end']) {
    const c = container(OLD_STORE, { does });
    const run = await c.start();
    assert.deepEqual(run.did, [...RUNS, ...STARTS], `${does}: ${run.said}`);
    assertConverted(c, does);
  }
});

test('a conversion that fails leaves the store as it was and starts nothing', options, async () => {
  const [ran] = RUNS;
  for (const [does, did, tools = {}] of [
    ['fails', [ran]], ['crashes at the end', [ran]], ['skips', [ran, ran]], ['stuck', [ran, ran]],
    ['is missing', []], ['does not run', []],
    // Room for a copy, but not for what the conversion can add to it.
    ['converts', [], { du: 'printf "1000\\tstore\\n"', df: 'printf "Avail\\n1400\\n"' }],
    ['converts', [], { du: 'exit 1' }], ['converts', [], { df: 'printf "Avail\\n-\\n"' }],
    ['converts', [ran, ran], { grep: 'exit 2' }], ['converts', [ran, ran], { sync: 'exit 1' }],
  ]) {
    const c = container(OLD_STORE, { does });
    for (const [tool, text] of Object.entries(tools)) program(c.at(`path/${tool}`), `#!/bin/sh\n${text}\n`);
    const what = `1.17 ${does}, ${JSON.stringify(tools)}`;
    // As a service it pauses, because Docker starts it again at once, also with a command from an
    // override file. install.sh has it run `true`.
    for (const [command, pause] of [[[], ['paused']], [['touch', 'started'], ['paused']], [['true'], []]]) {
      const run = await c.start({ command });
      assert.notEqual(run.status, 0, what);
      assert.deepEqual(run.did, [...did, ...pause], `${what}: Qdrant must not open the old store`);
      assert.equal(fs.existsSync(c.at('image/started')), false, what);
      assert.match(run.said, /The memory store was not changed/, what); // install.sh looks for this
      assert.deepEqual(filesOf(c.store), OLD_STORE, what);
    }
  }
});

test('a folder that 1.17 skips stops the conversion, which then names it', options, async () => {
  // 1.13 leaves one when it is stopped while it makes a collection. No Qdrant shows what is in it.
  const files = { ...OLD_STORE, 'collections/half made/0/segments/s1/CURRENT': 'MANIFEST-000001' };
  const c = container(files);
  const run = await c.start();
  assert.notEqual(run.status, 0);
  assert.match(run.said, /did not open everything in these folders of .*:\n\[qdrant-start\] half made\n\[qdrant-start\] If/);
  assert.match(run.said, /The memory store was not changed/);
  assert.deepEqual(filesOf(c.store), files);
});

test('a stop while the stores change places is told apart from one before that', options, async () => {
  const signal = '[ -e "$TEST_LOG.sent" ] || { touch "$TEST_LOG.sent"; kill -TERM $PPID; }';
  for (const [what, tool, first, did, unchanged] of [
    ['the old store cannot be moved', 'mv', 'case "$2" in */before-1.18-*) exit 1;; esac', [...RUNS, 'paused'], true],
    ['the new store cannot be moved', 'mv', 'case "$1" in */.converted) exit 1;; esac', [...RUNS, 'paused'], false],
    ['a signal between the two', 'mv', `case "$2" in */before-1.18-*) PATH="\${PATH#*:}" mv "$@"; ${signal}; exit;; esac`, RUNS, false],
    ['a signal after both', 'rm', `case "$2$(ls "\${2%/*}")" in */.converting*before-1.18-*) ${signal};; esac`, RUNS, false],
  ]) {
    const c = container(OLD_STORE);
    c.before(tool, first);
    const run = await c.start();
    assert.notEqual(run.status, 0, what);
    assert.deepEqual(run.did, did, what);
    // install.sh starts the old Qdrant again on these words. It must not when the store has moved.
    assert.equal(/The memory store was not changed/.test(run.said), unchanged, what);
    if (unchanged) assert.deepEqual(filesOf(c.store), OLD_STORE, what);
    fs.rmSync(c.at(`path/${tool}`));
    assert.equal((await c.start()).status, 0, what);
    assertConverted(c, what);
  }
});

test('a copy that cannot be removed silences no message and stops only a conversion', options, async () => {
  const stuck = 'case "$2" in */.converting) [ ! -e "$2" ] || exit 1;; esac';
  const c = container(OLD_STORE, { does: 'fails' });
  c.before('rm', stuck);
  for (const did of [[RUNS[0], 'paused'], ['paused']]) {
    const run = await c.start();
    assert.notEqual(run.status, 0);
    assert.deepEqual(run.did, did);
    assert.match(run.said, /The memory store was not changed/);
  }
  const converted = container({ ...NEW_STORE, '.converting/run/x': '' });
  converted.before('rm', stuck);
  assert.deepEqual((await converted.start()).did, STARTS);
});

test('a signal ends the conversion at once and leaves the store as it was', options, async () => {
  for (const signal of ['SIGINT', 'SIGTERM']) {
    for (const during of ['1.17', 'cp', 'sync']) {
      const what = `${signal} during ${during}`;
      const c = container(OLD_STORE, { does: during === '1.17' ? 'hangs' : 'converts' });
      if (during !== '1.17') c.before(during, 'echo "slow" >> "$TEST_LOG"; /bin/sleep 10');
      const started = Date.now();
      const run = await c.start({ during: async (process) => {
        while (during !== '1.17' && !c.did().includes('slow') && process.exitCode === null) await new Promise((resolve) => setTimeout(resolve, 20));
        process.kill(signal);
      } });
      assert.equal(run.status, 130, what);
      assert.ok(Date.now() - started < 9_000, `${what}: it took ${Date.now() - started} ms`);
      assert.equal(run.did.at(-1), during === '1.17' ? RUNS[0] : 'slow', what); // and no pause
      assert.match(run.said, /The memory store was not changed/, what);
      assert.deepEqual(filesOf(c.store), OLD_STORE, what);
      if (during === '1.17') assert.throws(() => process.kill(Number(fs.readFileSync(c.at('log.pid'), 'utf8')), 0), { code: 'ESRCH' }, what);
    }
  }
});

test('a signal also ends the wait for another start', options, async () => {
  const c = container(OLD_STORE, { does: 'hangs' });
  await c.start({ during: async () => {
    const waiting = c.start({ keepLog: true, during: async (process) => {
      await new Promise((resolve) => setTimeout(resolve, 500));
      process.kill('SIGTERM');
    } });
    const { status, said } = await waiting;
    assert.match(said, /Another start is working on this memory store/);
    assert.equal(status, 130);
    assert.ok(!c.did().includes('paused'), 'the first start had ended before');
    assert.ok(fs.existsSync(path.join(c.store, '.converting/store')), 'the first start still needs its copy');
  } });
  assert.equal(c.did().filter((line) => line.startsWith('ran')).length, 1);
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
