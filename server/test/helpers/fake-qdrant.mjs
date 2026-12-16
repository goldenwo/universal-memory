/**
 * The part of Qdrant a server boot and a memory write use, held in memory. Like the real one it
 * refuses a vector whose size is not the collection's: that is what the boot tests are about.
 *
 * `handle(method, pathname, body)` answers one request; `collections` maps a name to
 * { size, points }, where `points` maps a point id to the point as it was sent.
 */

const json = (body, status = 200) => new Response(JSON.stringify(body), {
  status, headers: { 'content-type': 'application/json' },
});

export function fakeQdrant() {
  const collections = new Map();
  const handle = async (method, pathname, body) => {
    const [, root, name, ...rest] = pathname.split('/');
    if (root !== 'collections') return json({ title: 'qdrant', version: '1.18.0' });
    const ok = (result) => json({ result, status: 'ok', time: 0 });
    const fail = (status, error) => json({ status: { error }, time: 0 }, status);
    const op = rest.join('/');
    const held = collections.get(name);
    if (op === '' && method === 'PUT') {
      if (held) return fail(409, `Collection \`${name}\` already exists!`);
      collections.set(name, { size: body.vectors.size, points: new Map() });
      return ok(true);
    }
    if (!held) return fail(404, `Collection \`${name}\` doesn't exist!`);
    if (op === '') return ok({ config: { params: { vectors: { size: held.size }, sparse_vectors: { bm25: {} } } } });
    if (op === 'index') return ok({ operation_id: 0, status: 'completed' });
    if (op === 'points' && method === 'PUT') {
      for (const p of body.points) {
        if (p.vector.length !== held.size) {
          return fail(400, `Vector dimension error: expected dim: ${held.size}, got ${p.vector.length}`);
        }
        held.points.set(p.id, p);
      }
      return ok({ operation_id: 0, status: 'completed' });
    }
    if (op === 'points/search') {
      return body.vector.length === held.size ? ok([]) : fail(400, `Vector dimension error: expected dim: ${held.size}, got ${body.vector.length}`);
    }
    if (op === 'points/scroll') {
      const user = body.filter?.must?.find((c) => c.key === 'userId')?.match.value;
      return ok({ points: [...held.points.values()].filter((p) => !user || p.payload.userId === user), next_page_offset: null });
    }
    return fail(500, `unexpected ${method} ${pathname}`);
  };
  return { collections, handle };
}
