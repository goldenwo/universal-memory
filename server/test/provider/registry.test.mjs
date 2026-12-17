/**
 * server/test/provider/registry.test.mjs — integration tests for the provider registry.
 *
 * Verifies that all four provider modules are loadable via the registry and that
 * supporting-surface filtering works correctly. The A2 skip-guard was lifted in A7
 * once A3-A6 shipped the openai/anthropic/google/ollama modules.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { providers, supportingProviders, getProvider } from '../../lib/provider/registry.mjs';
import { PRICING, isVectorSize } from '../../lib/pricing.mjs';

test('providers is a non-empty object map keyed by provider name', () => {
  assert.equal(typeof providers, 'object');
  assert.ok(Object.keys(providers).length > 0, 'registry should not be empty');
});

test('supportingProviders(surface) returns providers whose supports[surface]===true', () => {
  const embedSupports = supportingProviders('embeddings');
  assert.ok(embedSupports.includes('openai'));
  assert.ok(!embedSupports.includes('anthropic'), 'anthropic does not support embeddings');
});

test('getProvider(name) returns the module, throws on unknown', () => {
  assert.equal(getProvider('openai').providerName, 'openai');
  assert.throws(() => getProvider('bogus'), /unknown provider/);
});

test('a provider whose vector size is measured (skipModelValidation) does not state one to mem0', () => {
  const measured = Object.entries(providers).filter(([, p]) => p.supports.embeddings && p.defaults.skipModelValidation);
  assert.ok(measured.some(([name]) => name === 'ollama'));
  for (const [name, p] of measured) assert.equal('embeddingDims' in p.embedderConfig({}).config, false, name);
});

test('every other provider states the listed size of each embedding model it can be set to', () => {
  const stating = Object.entries(providers).filter(([, p]) => p.supports.embeddings && !p.defaults.skipModelValidation);
  assert.ok(stating.length > 0);
  for (const [name, p] of stating) {
    const listed = Object.entries(PRICING[name].models).filter(([, entry]) => entry.type === 'embed');
    assert.ok(listed.length > 0, name);
    for (const [model, { dim }] of listed) {
      assert.equal(p.embedderConfig({ UM_EMBEDDING_MODEL: model }).config.embeddingDims, dim, `${name}/${model}`);
    }
    // An unlisted one is refused at boot; with no size stated mem0 would first measure it with a paid call.
    assert.ok(isVectorSize(p.embedderConfig({ UM_EMBEDDING_MODEL: 'not-listed' }).config.embeddingDims), name);
  }
});
