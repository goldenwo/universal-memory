// server/test/retry.test.mjs — withRetry helper tests (C.11, §5.4 + §4.2.2)
//
// Covers:
//  - retry-exhausted → UPSTREAM_FAILURE (1 initial + N retries)
//  - retry-then-success returns the first successful result
//  - non-retryable (retryable === false) bails immediately
//  - timing matches §4.2.2: 100/200/400 ms backoff + per-step 0–50 ms jitter
//  - UM_UPSTREAM_RETRY_MAX env override is honored
//  - opts.maxRetries / baseDelayMs / jitterMaxMs are honored (test hooks)

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { withRetry } from '../lib/retry.mjs';

test('withRetry retries up to UM_UPSTREAM_RETRY_MAX (default 3) then throws UPSTREAM_FAILURE', async () => {
  let n = 0;
  const err = await withRetry(async () => {
    n++;
    throw Object.assign(new Error('transient'), { retryable: true });
  }, { maxRetries: 3, baseDelayMs: 1, jitterMaxMs: 0 }).catch((e) => e);
  assert.equal(n, 4, '1 initial + 3 retries');
  assert.equal(err.code, 'UPSTREAM_FAILURE');
  // Cause should preserve the underlying error
  assert.equal(err.cause?.message, 'transient');
});

test('withRetry returns first successful result', async () => {
  let n = 0;
  const r = await withRetry(async () => {
    if (++n < 2) throw Object.assign(new Error('once'), { retryable: true });
    return 'ok';
  }, { maxRetries: 3, baseDelayMs: 1, jitterMaxMs: 0 });
  assert.equal(r, 'ok');
  assert.equal(n, 2);
});

test('withRetry does NOT retry non-retryable errors', async () => {
  let n = 0;
  const err = await withRetry(async () => {
    n++;
    throw Object.assign(new Error('bad input'), { retryable: false });
  }, { maxRetries: 3, baseDelayMs: 1, jitterMaxMs: 0 }).catch((e) => e);
  assert.equal(n, 1, 'non-retryable should bail immediately');
  assert.equal(err.code, 'UPSTREAM_FAILURE');
});

// The three waits are read where withRetry asks the timer for them, and the test fires each
// timer itself. A clock cannot check them: Date.now() reads a 100 ms timer as 99 ms often enough
// (7 of 60 runs with the jitter at 0, node:22-bookworm) that the old ">= 100 ms" check failed on
// CI whenever the jitter came out 0 too, and it needed 50 ms of slack on the upper bound.
const turn = () => new Promise((resolve) => setImmediate(resolve));

// `random` pins Math.random for the run; undefined leaves the real one in place.
async function waitsAsked(t, random) {
  const held = [];
  t.mock.method(globalThis, 'setTimeout', (fn, ms) => { held.push({ fn, ms }); });
  if (random !== undefined) t.mock.method(Math, 'random', () => random);
  let attempts = 0;
  const done = withRetry(async () => {
    if (++attempts < 4) throw Object.assign(new Error('t'), { retryable: true });
    return 'ok';
  }, { maxRetries: 3 });
  const asked = [];
  for (let i = 1; i <= 3; i++) {
    await turn();
    assert.equal(held.length, 1, `after attempt ${i}: one timer asked for`);
    assert.equal(attempts, i, `attempt ${i + 1} does not start before its timer fires`);
    const { fn, ms } = held.pop();
    asked.push(ms);
    fn();
  }
  assert.equal(await done, 'ok');
  assert.equal(attempts, 4);
  assert.equal(held.length, 0, 'no wait after the attempt that succeeds');
  return asked;
}

test('withRetry timing: backoff is 100/200/400 ms + 0-50 ms jitter (§4.2.2)', async (t) => {
  await t.test('jitter at its lowest: 100/200/400 ms exactly', async (st) => {
    assert.deepEqual(await waitsAsked(st, 0), [100, 200, 400]);
  });
  await t.test('jitter at its highest: 150/250/450 ms exactly', async (st) => {
    assert.deepEqual(await waitsAsked(st, 1 - Number.EPSILON), [150, 250, 450]);
  });
  await t.test('real jitter: every wait is within 50 ms above its base', async (st) => {
    for (let run = 0; run < 50; run++) {
      const asked = await waitsAsked(st, undefined);
      st.mock.restoreAll();
      [100, 200, 400].forEach((base, i) => {
        assert.ok(asked[i] >= base && asked[i] <= base + 50, `wait ${i}: ${asked[i]} ms (want ${base}-${base + 50})`);
      });
    }
  });
});

test('withRetry respects UM_UPSTREAM_RETRY_MAX env override', async () => {
  const prev = process.env.UM_UPSTREAM_RETRY_MAX;
  process.env.UM_UPSTREAM_RETRY_MAX = '1';
  try {
    let n = 0;
    await withRetry(async () => {
      n++;
      throw Object.assign(new Error('e'), { retryable: true });
    }, { baseDelayMs: 1, jitterMaxMs: 0 }).catch(() => {});
    assert.equal(n, 2, '1 initial + 1 retry');
  } finally {
    if (prev === undefined) delete process.env.UM_UPSTREAM_RETRY_MAX;
    else process.env.UM_UPSTREAM_RETRY_MAX = prev;
  }
});

// UM_UPSTREAM_RETRY_MAX reads like every numeric env knob (lib/env-number.mjs). parseInt read
// ' ', 'abc' and '-1' as a bound below 0, so `attempt <= max` never held: fn never ran and
// every call failed with 'upstream failed'. '2x' was read as 2.
test('withRetry: a blank or malformed UM_UPSTREAM_RETRY_MAX falls back to 3, and fn still runs', async () => {
  const prev = process.env.UM_UPSTREAM_RETRY_MAX;
  const fast = { baseDelayMs: 0, jitterMaxMs: 0 };
  try {
    for (const raw of [' ', 'abc', '-1', '2x']) {
      process.env.UM_UPSTREAM_RETRY_MAX = raw;
      let ran = 0;
      const out = await withRetry(async () => { ran++; return 'ok'; }, fast);
      assert.equal(out, 'ok', `${JSON.stringify(raw)}: fn ran and its result came back`);
      assert.equal(ran, 1);
      let n = 0;
      await withRetry(async () => {
        n++;
        throw Object.assign(new Error('e'), { retryable: true });
      }, fast).catch(() => {});
      assert.equal(n, 4, `${JSON.stringify(raw)}: 1 initial + the default 3 retries`);
    }
    process.env.UM_UPSTREAM_RETRY_MAX = '0';
    let n0 = 0;
    await withRetry(async () => {
      n0++;
      throw Object.assign(new Error('e'), { retryable: true });
    }, fast).catch(() => {});
    assert.equal(n0, 1, "'0' still means no retries");
  } finally {
    if (prev === undefined) delete process.env.UM_UPSTREAM_RETRY_MAX;
    else process.env.UM_UPSTREAM_RETRY_MAX = prev;
  }
});

// Test hook: opts.maxRetries beats env so checkpoint tests can pass [0,0,0]-equivalent
test('withRetry: opts.maxRetries beats UM_UPSTREAM_RETRY_MAX', async () => {
  const prev = process.env.UM_UPSTREAM_RETRY_MAX;
  process.env.UM_UPSTREAM_RETRY_MAX = '99'; // env says 99
  try {
    let n = 0;
    await withRetry(async () => {
      n++;
      throw Object.assign(new Error('e'), { retryable: true });
    }, { maxRetries: 2, baseDelayMs: 1, jitterMaxMs: 0 }).catch(() => {});
    assert.equal(n, 3, '1 initial + 2 retries (opts beats env)');
  } finally {
    if (prev === undefined) delete process.env.UM_UPSTREAM_RETRY_MAX;
    else process.env.UM_UPSTREAM_RETRY_MAX = prev;
  }
});

// Errors without an explicit `retryable` field default to retryable
// (mem0/qdrant errors don't ship that hint by default — see helper docstring).
test('withRetry: errors without retryable field default to retryable=true', async () => {
  let n = 0;
  await withRetry(async () => {
    n++;
    throw new Error('plain'); // no .retryable
  }, { maxRetries: 2, baseDelayMs: 1, jitterMaxMs: 0 }).catch(() => {});
  assert.equal(n, 3, 'plain errors should retry by default');
});

// Sanity: passing fn=undefined should error cleanly, not loop.
test('withRetry: maxRetries=0 means 1 attempt total', async () => {
  let n = 0;
  await withRetry(async () => {
    n++;
    throw Object.assign(new Error('e'), { retryable: true });
  }, { maxRetries: 0, baseDelayMs: 1, jitterMaxMs: 0 }).catch(() => {});
  assert.equal(n, 1, 'maxRetries=0 should run exactly once');
});
