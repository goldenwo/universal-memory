// server/test/compose-contract.test.mjs — contract gate on docker-compose.yml.
//
// MEM0_MCP_PORT is read two different ways and the two readings conflict:
//   • docker-compose.yml `ports:` uses it as the HOST side of the mapping.
//   • memory-server also has `env_file: .env`, so the same value reaches the
//     container, where mem0-mcp-http.mjs reads MEM0_MCP_PORT to pick its
//     LISTEN port.
//
// Left alone, MEM0_MCP_PORT=6337 published host 6337 -> target 6335 while the
// server listened on 6337 inside (nothing on 6335), and the documented binding
// form "127.0.0.1:6337" parseInt'd to 127 -> listen on a privileged port ->
// EACCES. This bit a real migration.
//
// The fix is a literal `environment:` entry, which compose resolves ahead of
// `env_file`, pinning the container's listen port to 6335 no matter what .env
// says. These tests pin that fix in place: they assert the invariant
// "the container side is always 6335" statically, so it holds without needing
// docker in CI.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import YAML from 'yaml';
import { relayEnds } from '../bin/ollama-relay.mjs';

const SERVER_DIR = fileURLToPath(new URL('../', import.meta.url));
const COMPOSE_PATH = path.join(SERVER_DIR, 'docker-compose.yml');

const compose = YAML.parse(fs.readFileSync(COMPOSE_PATH, 'utf8'));
const memoryServer = compose?.services?.['memory-server'];

test('compose contract: memory-server exists and still inherits .env', () => {
  assert.ok(memoryServer, 'docker-compose.yml has no memory-server service');
  // The env_file is exactly why the pin below is required. If this ever goes
  // away the pin becomes optional — but until then it is load-bearing.
  assert.ok(memoryServer.env_file, 'memory-server no longer reads env_file — revisit the MEM0_MCP_PORT pin');
});

test('compose contract: container listen port is pinned to 6335 in environment', () => {
  const env = memoryServer.environment;
  assert.ok(env, 'memory-server has no environment block');
  // Support both compose env shapes (map or KEY=VALUE list).
  const value = Array.isArray(env)
    ? env.find((e) => String(e).startsWith('MEM0_MCP_PORT='))?.split('=').slice(1).join('=')
    : env.MEM0_MCP_PORT;
  assert.equal(
    String(value),
    '6335',
    'memory-server.environment.MEM0_MCP_PORT must pin the container listen port to 6335 '
      + '(a literal environment entry beats env_file, so .env cannot move the listen port)',
  );
});

test('compose contract: every published port targets container 6335', () => {
  const ports = memoryServer.ports ?? [];
  assert.ok(ports.length > 0, 'memory-server publishes no ports');
  for (const entry of ports) {
    // Long form: { target: 6335, published: ... }
    if (entry && typeof entry === 'object') {
      assert.equal(Number(entry.target), 6335, `port mapping targets ${entry.target}, not the pinned 6335`);
      continue;
    }
    // Short form: "<host-side>:<container-side>", where host-side may itself
    // be an interpolation carrying a host:port binding.
    const containerSide = String(entry).split(':').pop();
    assert.equal(
      containerSide,
      '6335',
      `port mapping "${entry}" targets container port ${containerSide}, but the server listens on 6335`,
    );
  }
});

test('compose contract: MEM0_MCP_PORT stays the host side of the mapping', () => {
  // The whole point of the pin is that MEM0_MCP_PORT still selects where the
  // service is PUBLISHED. If a refactor drops it from `ports:`, operators lose
  // the ability to move the host port at all.
  const ports = memoryServer.ports ?? [];
  const usesVar = ports.some((e) => (typeof e === 'object' ? JSON.stringify(e) : String(e)).includes('MEM0_MCP_PORT'));
  assert.ok(usesVar, 'MEM0_MCP_PORT no longer selects the published host port');
});

test('compose contract: mem0 history + capture counters persist by default', () => {
  // A default install kept mem0's history DB and um-counters.db (next to it) in
  // the container's /tmp, so both reset on every restart (2026-10-14 clean-room
  // install). The shipped stack mounts a host dir at /var/lib/mem0, and the
  // server uses it when MEM0_HISTORY_DB_PATH is unset (lib/history-db-path.mjs).
  // compose must NOT set MEM0_HISTORY_DB_PATH itself: 1.27.0 with that env and a
  // Docker-created (root-owned) mount crash-looped on SQLITE_CANTOPEN in the
  // clean room, and an older image has no fallback.
  const env = memoryServer.environment;
  const setsIt = Array.isArray(env)
    ? env.some((e) => String(e).startsWith('MEM0_HISTORY_DB_PATH='))
    : Object.prototype.hasOwnProperty.call(env, 'MEM0_HISTORY_DB_PATH');
  assert.equal(setsIt, false, 'memory-server.environment must not set MEM0_HISTORY_DB_PATH (older images would crash-loop on an unwritable mount)');
  const volumes = (memoryServer.volumes ?? []).map((v) => (typeof v === 'object' ? `${v.source}:${v.target}` : String(v)));
  assert.ok(volumes.some((v) => /:\/var\/lib\/mem0(:rw)?$/.test(v)), `no volume mounted at /var/lib/mem0 (volumes: ${volumes.join(', ')})`);
});

test('compose contract: the bundled qdrant sends no usage statistics', () => {
  // Qdrant reports usage to its makers unless told otherwise, and the README promises no
  // telemetry.
  assert.equal(compose?.services?.qdrant?.environment?.QDRANT__TELEMETRY_DISABLED, 'true');
});

test('compose contract: the bundled qdrant does not let other websites read memories', () => {
  // Qdrant's default sends the allow header to any origin, and an install can be without a password.
  assert.equal(compose?.services?.qdrant?.environment?.QDRANT__SERVICE__ENABLE_CORS, 'false');
});

test('compose contract: qdrant and the server take the same password, and none when .env has none', () => {
  // A key without a value: compose fills it from the shell or .env, and leaves the variable out when
  // neither has it. Any default (`${...:-}`) would set it to nothing, and Qdrant refuses everyone on
  // an empty key.
  for (const service of ['qdrant', 'memory-server']) {
    const env = compose?.services?.[service]?.environment ?? {};
    assert.ok(Object.hasOwn(env, 'QDRANT__SERVICE__API_KEY'), `${service} does not get the password`);
    assert.equal(env.QDRANT__SERVICE__API_KEY, null, `${service}: write the name with no value`);
  }
});

test('compose contract: the bundled qdrant is one that old stores and the js client can use', () => {
  // docker-compose.yml has the reasons. Raising it takes a run of qdrant-upgrade.integration.test.mjs.
  const image = compose?.services?.qdrant?.image;
  assert.match(image, /^qdrant\/qdrant:v1\.\d+\.\d+$/, 'write the image as qdrant/qdrant:v1.X.Y, so that this test can read its version');
  const [, minor, patch] = image.match(/v1\.(\d+)\.(\d+)$/).map(Number);
  assert.ok(minor > 19 || (minor === 19 && patch >= 2), `${image}: before 1.19.2 a power cut during a write can stop Qdrant from starting again`);
  assert.ok(minor < 22, `${image}: from 1.22 the image has no shell, and bin/qdrant-start.sh needs one`);

  const nightly = YAML.parse(fs.readFileSync(path.join(SERVER_DIR, '../.github/workflows/nightly.yml'), 'utf8'));
  assert.equal(nightly.jobs['mq-quality-gate'].services.qdrant.image, image, 'nightly.yml must test the version we ship');
});

test('compose contract: a store from qdrant 1.17 or older is converted before the bundled qdrant opens it', () => {
  // 1.18 and later open such a store (every install before v1.33.0 has one) as almost empty,
  // report it healthy and log no error. 1.17 is the last version that converts it.
  const { qdrant, 'qdrant-converter': converter } = compose.services;
  assert.equal(converter?.image, 'qdrant/qdrant:v1.17.1', 'the converter must stay on the last version that reads the old format');
  assert.equal(converter.profiles, undefined, 'a profile would leave it out of a plain `docker compose up -d`');
  assert.equal(converter.restart, 'no');

  const [shell, script, folder] = qdrant.entrypoint;
  assert.equal(shell, 'bash');
  assert.ok(qdrant.volumes.includes(`./bin/qdrant-start.sh:${script}:ro`), 'qdrant does not start through bin/qdrant-start.sh');
  const [volume] = converter.volumes[0].split(':');
  assert.ok(Object.hasOwn(compose.volumes, volume));
  assert.ok(qdrant.volumes.includes(`${volume}:${folder}:ro`), 'qdrant does not see what the converter service leaves');
  assert.equal(qdrant.depends_on?.['qdrant-converter']?.condition, 'service_completed_successfully', 'qdrant must wait until the program is there');

  // install.sh names the script and the folder itself, for people whose override file replaces the entrypoint.
  const install = fs.readFileSync(path.join(SERVER_DIR, 'install.sh'), 'utf8');
  assert.ok(install.includes(`--entrypoint ${shell} qdrant /${script} /${folder} true`), 'install.sh converts in another way than the container');
  // On Windows, Git Bash turns a path with one slash into C:/Program Files/Git/... for docker.exe.
  for (const line of install.split('\n').filter((l) => /^[^#]*(_compose|docker) (run|exec) /.test(l))) {
    assert.doesNotMatch(line, /\s\/\w/, 'a path in a container needs two slashes here');
  }
});

// The Ollama relay (profile ollama-relay): on a native Linux engine the container cannot
// reach an Ollama that listens on the host's 127.0.0.1, its default there. One half shares
// the host's network, the other sits on the compose network under the name Docker Desktop
// gives the host; install.sh turns the profile on.
const relayHost = compose?.services?.['ollama-relay-host'];
const relayNetwork = compose?.services?.['ollama-relay'];

test('compose contract: the Ollama relay is off unless its profile is on', () => {
  // A service without a profile starts everywhere, and compose pulls a service's image even
  // at scale 0, so the profile is what keeps this out of every other install.
  for (const [name, svc] of Object.entries({ 'ollama-relay-host': relayHost, 'ollama-relay': relayNetwork })) {
    assert.ok(svc, `docker-compose.yml has no ${name} service`);
    assert.deepEqual(svc.profiles, ['ollama-relay'], `${name} must carry the ollama-relay profile`);
    assert.equal(svc.image, memoryServer.image, `${name} must run the image memory-server runs`);
    assert.equal(svc.ports, undefined, `${name} must publish nothing on the host`);
  }
  assert.equal(memoryServer.network_mode, undefined, 'memory-server itself stays off the host network');
});

test('compose contract: only the host half is on the host network, and the two share one socket folder', () => {
  assert.equal(relayHost.network_mode, 'host');
  assert.equal(relayNetwork.network_mode, undefined);
  assert.deepEqual(relayNetwork.networks?.default?.aliases, ['host.docker.internal']);
  const socketDir = path.posix.dirname(relayEnds('host', { OLLAMA_HOST: 'http://host.docker.internal:11434' }).listen.path);
  const socketMount = (svc) => svc.volumes.filter((v) => v.endsWith(`:${socketDir}`));
  assert.equal(socketMount(relayHost).length, 1);
  assert.deepEqual(socketMount(relayHost), socketMount(relayNetwork));
});

test('compose contract: each relay half runs the relay script with what it needs and no more', () => {
  for (const [svc, half] of [[relayHost, 'host'], [relayNetwork, 'network']]) {
    // From .env itself: in an `environment:` entry a shell's OLLAMA_HOST would win over it.
    assert.ok([svc.env_file].flat().includes('.env'), `${half}: OLLAMA_HOST comes from .env`);
    assert.equal(svc.environment, undefined);
    const [program, script] = svc.entrypoint;
    assert.equal(program, 'node');
    assert.deepEqual(svc.command, [half]);
    const mount = svc.volumes.map((v) => v.split(':')).find(([, target]) => target === script);
    assert.ok(mount, `${half}: ${script} must be mounted, the image does not have it`);
    assert.equal(mount[2], 'ro');
    assert.ok(fs.existsSync(path.join(SERVER_DIR, mount[0])), `${mount[0]} does not exist`);
    assert.deepEqual(
      [svc.user, svc.cap_drop, svc.cap_add, svc.read_only], ['0:0', ['ALL'], ['DAC_OVERRIDE'], true],
      `${half}: root for the socket folder docker creates, and nothing else of root's`,
    );
  }
});

test('compose contract: a local build runs the relay from the built image', () => {
  const build = YAML.parse(fs.readFileSync(path.join(SERVER_DIR, 'docker-compose.build.yml'), 'utf8'));
  for (const name of ['ollama-relay-host', 'ollama-relay']) {
    assert.equal(build.services[name]?.image, build.services['memory-server'].image);
    assert.deepEqual(build.services[name]?.build, build.services['memory-server'].build, `${name} without build: would be pulled`);
  }
});
