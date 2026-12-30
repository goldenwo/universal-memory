// server/eval/lib/record.mjs — where an evaluation writes its record.
//
// Records of earlier runs are what later runs are compared with, so a run never replaces one
// unless the operator names it with --out.

import { mkdir, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const RESULTS = fileURLToPath(new URL('../results/', import.meta.url));

/** The value of `--out`, or undefined. */
export function outArg(argv) {
  const at = argv.indexOf('--out');
  return at === -1 ? undefined : argv[at + 1];
}

/**
 * Writes `result` to the file that `--out` names, else to the first free
 * `results/<today>-<name>-run<N>.json`. With `latest` also to `results/<name>-latest.json`,
 * which every run replaces. Returns the path of the record.
 */
export async function writeRecord(name, result, { argv = process.argv, latest = false, dir = RESULTS, now = new Date() } = {}) {
  const text = JSON.stringify(result, null, 2) + '\n';
  const out = outArg(argv);
  await mkdir(out ? dirname(out) : dir, { recursive: true });
  if (out) await writeFile(out, text, 'utf8');
  const written = out ?? await writeToFreeRun(join(dir, `${now.toISOString().slice(0, 10)}-${name}`), text);
  if (latest) await writeFile(join(dir, `${name}-latest.json`), text, 'utf8');
  return written;
}

async function writeToFreeRun(prefix, text) {
  for (let run = 1; ; run++) {
    const path = `${prefix}-run${run}.json`;
    try {
      await writeFile(path, text, { encoding: 'utf8', flag: 'wx' }); // fails when the file exists
      return path;
    } catch (e) {
      if (e.code !== 'EEXIST') throw e;
    }
  }
}
