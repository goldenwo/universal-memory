#!/usr/bin/env node
// server/bin/ollama-relay.mjs — lets the memory-server container use an Ollama that listens
// only on the host's 127.0.0.1, Ollama's default on Linux, without opening it to anything
// else. Two copies run, one per network, and meet at a unix socket in a folder they share:
//
//   memory-server → http://host.docker.internal:11434 → `network` half (compose network)
//                 → unix socket → `host` half (host network) → localhost:11434 → Ollama
//
// A socket rather than a port on the Docker bridge: no new listening port on the host, and
// no host firewall rule to add. It copies bytes and does not look at them. Compose runs it
// from the checkout (docker-compose.yml, profile ollama-relay), so it needs only Node and
// works with any image version. Both halves read OLLAMA_HOST from .env, like the server.

import fs from 'node:fs';
import net from 'node:net';
import { pipeline } from 'node:stream';
import { pathToFileURL } from 'node:url';

const SOCKET = '/run/ollama-relay/ollama.sock';

/**
 * Where one half listens and connects.
 * @param {string} half - 'host' or 'network'
 * @param {Record<string, string|undefined>} env - needs OLLAMA_HOST, a URL
 * @returns {{listen: object, connect: object}} net.Server#listen and net.connect options
 */
export function relayEnds(half, env) {
  let url;
  try { url = new URL(env.OLLAMA_HOST); } catch { /* reported below */ }
  if (!url?.hostname) throw new Error(`OLLAMA_HOST must be a URL like http://host.docker.internal:11434, got "${env.OLLAMA_HOST ?? ''}"`);
  const port = Number(url.port) || (url.protocol === 'https:' ? 443 : 80);
  // localhost, not 127.0.0.1: an Ollama bound to ::1 is found too.
  if (half === 'host') return { listen: { path: SOCKET }, connect: { host: 'localhost', port } };
  if (half === 'network') return { listen: { port }, connect: { path: SOCKET } };
  throw new Error(`which half? Expected host or network, got "${half ?? ''}"`);
}

const show = (end) => end.path ?? `${end.host ?? ''}:${end.port}`;

/**
 * Copy every connection made to `listen` to a new one made to `connect`.
 * @param {{listen: object, connect: object}} ends
 * @returns {net.Server}
 */
export function startRelay({ listen, connect }) {
  // A process that died keeps its socket file, and listening on it again would fail.
  if (listen.path && process.platform !== 'win32') fs.rmSync(listen.path, { force: true });
  // Half-open: the end of one direction must not cut off what the other still carries.
  return net.createServer({ allowHalfOpen: true }, (caller) => {
    const target = net.connect({ ...connect, allowHalfOpen: true });
    let connected = false;
    target.once('connect', () => { connected = true; });
    target.on('error', (err) => {
      if (!connected) console.error(`[ollama-relay] cannot reach ${show(connect)}: ${err.code}`);
    });
    // When one side fails, pipeline closes both. Nothing to add: the caller sees it.
    pipeline(caller, target, () => {});
    pipeline(target, caller, () => {});
  }).listen(listen);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const ends = relayEnds(process.argv[2], process.env);
  startRelay(ends).on('listening', () => console.log(`[ollama-relay] ${show(ends.listen)} -> ${show(ends.connect)}`));
  // Compose stops a container with SIGTERM; as PID 1, node would ignore it for 10 s.
  for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => process.exit(0));
}
