// server/test/ollama-relay.test.mjs — the relay that lets the container use an Ollama which
// listens only on the host's loopback (docker-compose.yml, profile ollama-relay).
//
// Each half runs in its own network namespace under compose. Here both run in this process,
// so the compose-network half listens on a port of its own.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import path from 'node:path';
import { once } from 'node:events';
import { relayEnds, startRelay } from '../bin/ollama-relay.mjs';
import { tempDir } from './helpers/tmpdir.mjs';

const socketPath = () => (process.platform === 'win32'
  ? `\\\\.\\pipe\\um-ollama-relay-${process.pid}-${Math.random().toString(36).slice(2)}`
  : path.join(tempDir('um-relay-'), 'ollama.sock'));

async function listening(server) {
  if (!server.listening) await once(server, 'listening');
  return server;
}

/** Both halves in front of an HTTP server. Returns the URL to call and a close function. */
async function relayTo(t, handler) {
  const upstream = await listening(http.createServer(handler).listen(0, '127.0.0.1'));
  const sock = socketPath();
  const hostHalf = await listening(startRelay({ listen: { path: sock }, connect: { host: '127.0.0.1', port: upstream.address().port } }));
  const networkHalf = await listening(startRelay({ listen: { host: '127.0.0.1', port: 0 }, connect: { path: sock } }));
  t.after(() => { for (const s of [networkHalf, hostHalf, upstream]) { s.close(); s.closeAllConnections?.(); } });
  return { url: `http://127.0.0.1:${networkHalf.address().port}`, sock, upstream };
}

test('each half takes its port from OLLAMA_HOST, so .env stays the one place to set it', () => {
  const env = { OLLAMA_HOST: 'http://host.docker.internal:11500' };
  assert.equal(relayEnds('host', env).connect.port, 11500);
  assert.equal(relayEnds('network', env).listen.port, 11500);
  assert.equal(relayEnds('host', env).listen.path, relayEnds('network', env).connect.path);
  assert.equal(relayEnds('network', { OLLAMA_HOST: 'http://host.docker.internal' }).listen.port, 80);
  assert.equal(relayEnds('network', { OLLAMA_HOST: 'https://host.docker.internal' }).listen.port, 443);
});

test('the host half connects to loopback and listens on no port', () => {
  const { listen, connect } = relayEnds('host', { OLLAMA_HOST: 'http://host.docker.internal:11434' });
  assert.equal(connect.host, 'localhost');
  assert.equal(listen.port, undefined);
});

test('a half with no usable address or an unknown name refuses to start', () => {
  assert.throws(() => relayEnds('host', {}), /OLLAMA_HOST/);
  assert.throws(() => relayEnds('host', { OLLAMA_HOST: 'localhost' }), /OLLAMA_HOST/);
  assert.throws(() => relayEnds('sideways', { OLLAMA_HOST: 'http://x:1' }), /host.*network/);
});

test('a request and a large reply pass through both halves unchanged', async (t) => {
  const big = 'x'.repeat(5_000_000);
  const { url } = await relayTo(t, async (req, res) => {
    const body = [];
    for await (const chunk of req) body.push(chunk);
    // Close the connection at once, so a relay that drops what is still in flight shows.
    res.writeHead(200, { connection: 'close' });
    res.end(JSON.stringify({ got: Buffer.concat(body).length, host: req.headers.host, big }));
  });
  const res = await fetch(`${url}/api/embed`, { method: 'POST', body: 'y'.repeat(1_000_000) });
  const reply = await res.json();
  assert.equal(reply.got, 1_000_000);
  assert.equal(reply.big.length, big.length);
  assert.equal(reply.host, new URL(url).host, 'the Host header is passed on as sent');
});

test('a reply that streams arrives as it is written, not at the end', async (t) => {
  let finish;
  const { url } = await relayTo(t, (req, res) => { res.write('first'); finish = () => res.end('last'); });
  const reader = (await fetch(url)).body.getReader();
  assert.equal(Buffer.from((await reader.read()).value).toString(), 'first');
  finish();
  assert.equal(Buffer.from((await reader.read()).value).toString(), 'last');
});

test('with Ollama down the caller gets an error, and the relay serves the next one', async (t) => {
  const { url, upstream } = await relayTo(t, (req, res) => res.end('ok'));
  const { port } = upstream.address();
  upstream.close(); upstream.closeAllConnections();
  await once(upstream, 'close');
  await assert.rejects(fetch(url));
  const back = await listening(http.createServer((req, res) => res.end('back')).listen(port, '127.0.0.1'));
  t.after(() => { back.close(); back.closeAllConnections(); });
  assert.equal(await (await fetch(url)).text(), 'back');
});

test('a caller that gives up is hung up on at Ollama too, so it stops generating', async (t) => {
  let dropped;
  const gone = new Promise((resolve) => { dropped = resolve; });
  const { url } = await relayTo(t, (req, res) => { res.write('tok'); res.on('close', dropped); });
  const giveUp = new AbortController();
  const res = await fetch(url, { signal: giveUp.signal });
  await res.body.getReader().read();
  giveUp.abort();
  await gone;
});

test('a socket file left by the last run does not stop the host half', { skip: process.platform === 'win32' }, async (t) => {
  const sock = socketPath();
  // A process that died keeps its socket file: bind one, then take the listener away uncleanly.
  const dead = await listening(net.createServer().listen(sock));
  fs.renameSync(sock, `${sock}.kept`);
  dead.close();
  await once(dead, 'close');
  fs.renameSync(`${sock}.kept`, sock);
  const half = await listening(startRelay({ listen: { path: sock }, connect: { host: '127.0.0.1', port: 1 } }));
  t.after(() => half.close());
  assert.ok(half.listening);
});
