// cli/test/helpers/backends.mjs — the two services a reindex talks to, over real HTTP, so the
// tests can run `node cli/reindex.mjs` itself with nothing injected.
//
// Qdrant: an in-memory stand-in by default. With UM_QDRANT_INTEGRATION=1 (CI's build + smoke
// job) the same tests go to the real one at QDRANT_HOST:QDRANT_PORT instead, which is what keeps
// the stand-in honest. Its name rules (409 for a taken name, 400 for a name held by an alias,
// an alias dying with its collection) were measured on 1.13.0 and 1.19.0. New vectors for a list
// with an unknown id: a 404, and only a part of the others gets theirs, some multiple of 32 less
// what is unknown among them (measured on 1.17.1 and 1.19.2).
// Ollama and OpenAI: always a stand-in. Texts that share words get similar vectors, so search works.

import http from 'node:http';
import { createHash } from 'node:crypto';
import { qdrantConnection } from '../../../server/lib/qdrant-connection.mjs';

/** A vector of `size` that is close to the vectors of texts with the same words. */
export function vectorFor(text, size) {
  const v = new Array(size).fill(0.001);
  for (const word of String(text).toLowerCase().match(/[a-z0-9]+/g) ?? []) {
    v[createHash('md5').update(word).digest().readUInt32BE(0) % size] += 1;
  }
  return v;
}

async function listen(handle) {
  const server = http.createServer(async (req, res) => {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const text = Buffer.concat(chunks).toString('utf8');
    let reply;
    try {
      reply = await handle(req.method, req.url, text);
    } catch (err) {
      reply = { status: 500, body: { status: { error: `test backend: ${err.stack}` } } };
    }
    res.writeHead(reply.status, { 'content-type': 'application/json' });
    res.end(typeof reply.body === 'string' ? reply.body : JSON.stringify(reply.body));
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  return {
    host: '127.0.0.1',
    port: server.address().port,
    close: () => new Promise((r) => { server.closeAllConnections(); server.close(r); }),
  };
}

/**
 * @param {Record<string, number>} models  model name → vector size
 * @returns {Promise<object>} `url`, and `answer`: set it to `(text) => reply | undefined` to
 *   answer a request for the vector of that text differently
 */
export async function startOllama(models) {
  const ollama = { answer: null };
  const server = await listen(async (method, url, text) => {
    const body = text ? JSON.parse(text) : {};
    if (url === '/api/tags') return { status: 200, body: { models: Object.keys(models).map((m) => ({ name: `${m}:latest` })) } };
    if (url === '/api/pull') return { status: 200, body: { status: 'success' } };
    const size = models[body.model];
    if (!size) return { status: 404, body: { error: `model "${body.model}" not found` } };
    if (url === '/api/embeddings') return ollama.answer?.(body.prompt) ?? { status: 200, body: { embedding: vectorFor(body.prompt, size) } };
    if (url === '/api/embed') return { status: 200, body: { embeddings: [].concat(body.input).map((t) => vectorFor(t, size)) } };
    return { status: 500, body: { error: `unexpected ${method} ${url}` } };
  });
  return Object.assign(ollama, server, { url: `http://${server.host}:${server.port}` });
}

/**
 * OpenAI's embeddings endpoint, with the limits it documents: 2,048 texts, 300,000 tokens (a byte
 * counted as one, never fewer), no empty text. The vectors come back in reverse, with their index:
 * it documents no order. `requests` collects the texts of each request; `before`, when a test sets
 * it, is called before one is answered, with the pid the test put in `client`. `refuse`, when a
 * test sets it, is asked with the texts of a request and answers 400 for it when it says so.
 *
 * @param {Record<string, number>} models  model name → vector size
 */
export async function startOpenAI(models) {
  const requests = [];
  const openai = { requests, client: null, before: null, refuse: null };
  const server = await listen(async (method, url, text) => {
    openai.before?.(openai.client);
    if (url !== '/v1/embeddings') return { status: 500, body: { error: { message: `unexpected ${method} ${url}` } } };
    const { model, input, encoding_format: format } = JSON.parse(text);
    const texts = [].concat(input);
    requests.push(texts);
    const bytes = texts.reduce((n, t) => n + Buffer.byteLength(t), 0);
    if (texts.length > 2048 || bytes > 300_000 || texts.includes('')) return { status: 400, body: { error: { message: 'over a limit' } } };
    if (openai.refuse?.(texts)) return { status: 400, body: { error: { message: 'this input is too long' } } };
    const data = texts.map((t, index) => {
      const v = vectorFor(t, models[model]);
      return { object: 'embedding', index, embedding: format === 'base64' ? Buffer.from(new Float32Array(v).buffer).toString('base64') : v };
    });
    return { status: 200, body: { object: 'list', model, data: data.reverse(), usage: { prompt_tokens: 1, total_tokens: 1 } } };
  });
  return Object.assign(openai, server, { url: `http://${server.host}:${server.port}/v1` });
}

const ok = (result) => ({ status: 200, body: { result, status: 'ok', time: 0 } });
const fail = (status, error) => ({ status, body: { status: { error: `Wrong input: ${error}` }, time: 0 } });

function holds(point, condition) {
  if (condition.is_empty) {
    const v = point.payload?.[condition.is_empty.key];
    return v === undefined || v === null || (Array.isArray(v) && v.length === 0);
  }
  if (condition.match && 'value' in condition.match) {
    return [].concat(point.payload?.[condition.key]).includes(condition.match.value);
  }
  throw new Error(`filter condition not supported here: ${JSON.stringify(condition)}`);
}
const passes = (point, filter) =>
  (filter?.must ?? []).every((c) => holds(point, c)) && !(filter?.must_not ?? []).some((c) => holds(point, c)) &&
  (!filter?.should?.length || filter.should.some((c) => holds(point, c)));

const cosine = (a, b) => {
  const dot = (x, y) => x.reduce((n, v, i) => n + v * y[i], 0);
  return dot(a, b) / (Math.sqrt(dot(a, a) * dot(b, b)) || 1);
};

function createFakeQdrant() {
  const collections = new Map();
  const aliases = new Map();
  const view = (p, body) => ({
    id: p.id,
    ...(body.with_payload === false ? {} : { payload: structuredClone(p.payload) }),
    ...(body.with_vector ? { vector: p.vector } : {}),
  });

  return async (method, url, text) => {
    const body = text ? JSON.parse(text) : {};
    const [, root, name, ...rest] = url.split('?')[0].split('/').map(decodeURIComponent);
    const op = rest.join('/');
    if (root === '') return { status: 200, body: { title: 'qdrant - vector search engine', version: '1.18.0' } };
    if (root === 'aliases') return ok({ aliases: [...aliases].map(([alias_name, collection_name]) => ({ alias_name, collection_name })) });
    if (root !== 'collections') throw new Error(`unexpected ${method} ${url}`);
    if (name === undefined) return ok({ collections: [...collections.keys()].map((n) => ({ name: n })) });

    if (name === 'aliases' && method === 'POST') {
      const next = new Map(aliases);
      for (const { create_alias: c, delete_alias: d } of body.actions) {
        if (d) next.delete(d.alias_name);
        if (!c) continue;
        if (collections.has(c.alias_name)) return fail(409, `Collection \`${c.alias_name}\` already exists!`);
        if (!collections.has(c.collection_name)) return fail(404, `Collection \`${c.collection_name}\` doesn't exist!`);
        next.set(c.alias_name, c.collection_name);
      }
      aliases.clear();
      for (const [k, v] of next) aliases.set(k, v);
      return ok(true);
    }
    if (op === '' && method === 'PUT') {
      if (collections.has(name)) return fail(409, `Collection \`${name}\` already exists!`);
      if (aliases.has(name)) return fail(400, `Can't create collection with name ${name}. Alias with the same name already exists`);
      collections.set(name, { params: body, points: new Map() });
      return ok(true);
    }
    if (op === '' && method === 'DELETE') {
      for (const [alias, target] of aliases) if (target === name) aliases.delete(alias);
      return ok(collections.delete(name));
    }
    const held = collections.get(aliases.get(name) ?? name);
    if (op === 'exists') return ok({ exists: held !== undefined });
    if (!held) return fail(404, `Collection \`${name}\` doesn't exist!`);
    const matching = () => [...held.points.values()].filter((p) => passes(p, body.filter));
    if (op === '') return ok({ status: 'green', points_count: held.points.size, config: { params: held.params } });
    if (op === 'index') return ok({ operation_id: 0, status: 'completed' });
    if (op === 'points' && method === 'PUT') {
      const { size } = held.params.vectors;
      for (const p of body.points) {
        if (p.vector.length !== size) return fail(400, `Vector dimension error: expected dim: ${size}, got ${p.vector.length}`);
      }
      for (const p of body.points) held.points.set(p.id, p);
      return ok({ operation_id: 0, status: 'completed' });
    }
    if (op === 'points' && method === 'POST') return ok(body.ids.map((id) => held.points.get(id)).filter(Boolean).map((p) => view(p, body)));
    if (op === 'points/vectors' && method === 'PUT') {
      for (let i = 0; i < body.points.length; i += 32) {
        const some = body.points.slice(i, i + 32);
        for (const p of some) if (held.points.has(p.id)) held.points.get(p.id).vector = p.vector;
        const gone = some.find((p) => !held.points.has(p.id));
        if (gone) return { status: 404, body: { status: { error: `Not found: No point with id ${gone.id} found` }, time: 0 } };
      }
      return ok({ operation_id: 0, status: 'completed' });
    }
    if (op === 'points/scroll') {
      const limit = body.limit ?? 10;
      const found = matching().sort((a, b) => (String(a.id) < String(b.id) ? -1 : 1)).filter((p) => body.offset == null || String(p.id) >= String(body.offset));
      return ok({ points: found.slice(0, limit).map((p) => view(p, body)), next_page_offset: found[limit]?.id ?? null });
    }
    if (op === 'points/count') return ok({ count: matching().length });
    if (op === 'points/search') {
      const hits = matching().map((p) => ({ ...view(p, body), score: cosine(body.vector, p.vector), version: 0 }));
      return ok(hits.filter((h) => h.score >= (body.score_threshold ?? -1)).sort((a, b) => b.score - a.score).slice(0, body.limit ?? 10));
    }
    if (op === 'points/delete') {
      for (const id of body.points ?? matching().map((p) => p.id)) held.points.delete(id);
      return ok({ operation_id: 0, status: 'completed' });
    }
    throw new Error(`unexpected ${method} ${url}`);
  };
}

/**
 * @returns {Promise<object>} `host`/`port` to point the CLI at, `call` to reach Qdrant from the
 *   test, and `intercept`: set it to `(method, path) => reply | undefined` to answer a request
 *   in Qdrant's place, which is how the tests break a run at a chosen moment.
 */
export async function startQdrant() {
  const real = process.env.UM_QDRANT_INTEGRATION
    ? `http://${process.env.QDRANT_HOST ?? 'localhost'}:${process.env.QDRANT_PORT ?? 6333}`
    : null;
  const backend = real
    ? async (method, url, text) => {
      const headers = { 'content-type': 'application/json', ...qdrantConnection().headers };
      const r = await fetch(real + url, { method, headers, body: text || undefined });
      return { status: r.status, body: await r.text() };
    }
    : createFakeQdrant();
  const qdrant = { intercept: null };
  const server = await listen(async (method, url, text) =>
    (await qdrant.intercept?.(method, url.split('?')[0], text)) ?? backend(method, url, text));
  const call = async (method, url, body) => {
    const { status, body: reply } = await backend(method, url, body === undefined ? '' : JSON.stringify(body));
    const parsed = typeof reply === 'string' ? JSON.parse(reply) : reply;
    if (status !== 200) throw new Error(`${method} ${url}: ${status} ${JSON.stringify(parsed)}`);
    return parsed.result;
  };
  return Object.assign(qdrant, server, { call });
}
