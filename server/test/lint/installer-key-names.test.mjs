/**
 * The installer is bash and runs before there is a checkout, so it cannot ask the provider modules
 * which API keys they read: it repeats their names in five places. A name missing from one of them
 * fails quietly (a key that never reaches .env, a check that calls a working setup broken), so each
 * place must name exactly what the module's `requires` names. A new provider with a key fails here
 * until it is in all of them.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { providers } from '../../lib/provider/registry.mjs';

const read = (file) => readFileSync(new URL(`../../../${file}`, import.meta.url), 'utf8');
const server = read('server/install.sh');
const installer = read('installer/install.sh');
const wizard = read('installer/wizard-lib.sh');

// What each place says about provider `p`; OpenAI's keys are in the writer's fixed part.
const places = {
  'server/install.sh, what goes into .env': (p) => (p === 'openai'
    ? server.match(/^\tprintf '(?:UM_)?OPENAI_API_KEY=%s\\n'/gm)?.join('\n')
    : server.match(new RegExp(`^if _um_uses ${p}; then _UM_PROVIDER_VARS\\+=\\((.*)\\); fi$`, 'm'))?.[1]),
  'server/install.sh, --verify: the names it reports': (p) => server.match(new RegExp(`_ev_need ${p} +"([^"]*)"`))?.[1],
  'server/install.sh, --verify: the values it accepts': (p) => server.match(new RegExp(`_ev_need ${p} +"[^"]*" +(.*)$`, 'm'))?.[1],
  // The check alone, not the message or the prompt beside it, which repeat the names.
  'installer/install.sh, what counts as a key': (p) => (p === 'openai'
    ? installer.match(/^      openai\)\n +\[\[ -n "([^"]*)" \]\]/m)?.[1]
    : installer.match(new RegExp(`^ +${p}\\) +names="([^"]*)"`, 'm'))?.[1]),
  'installer/wizard-lib.sh, what counts as a key': (p) => wizard.match(new RegExp(`^ +${p}\\) +\\[\\[ -n "([^"]*)" \\]\\]`, 'm'))?.[1],
};

for (const [name, { requires }] of Object.entries(providers)) {
  if (requires.length === 0) continue;
  for (const [place, find] of Object.entries(places)) {
    test(`${place}: ${name} has the keys its module reads`, () => {
      const text = find(name);
      assert.ok(text, `nothing found for ${name}`);
      assert.deepEqual([...new Set(text.match(/\b[A-Z_]+_API_KEY\b/g))].sort(), [...requires].sort());
    });
  }
}
