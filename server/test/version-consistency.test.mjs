/**
 * Cross-manifest version-drift gate.
 *
 * Mechanizes the #86 release-audit check: v1.1.0 was nearly tagged with
 * server/package.json frozen, and the v1.2.0 flip review caught the claude-code
 * plugin manifest stale at 1.1.0 — both found by MANUAL audit, not CI. This test
 * fails CI if a release artifact's version drifts from the server's single source.
 *
 * Policy (which manifests track the server release version):
 *   - server/package.json                                      → the single source (server/lib/version.mjs reads it)
 *   - plugins/claude-code/.../.claude-plugin/plugin.json       → MUST track (user-installed; bumped at every prior tag)
 *   - .claude-plugin/marketplace.json (universal-memory entry)  → MUST track (what `claude plugin install` and
 *     `codex plugin add` advertise — #159 T8; Codex installs the same entry since the MCP-only
 *     plugins/codex copy was retired in 2026-10)
 *   - plugins/claude-code/.../.antigravity-plugin/plugin.json  → MUST track (#410: the same plugin folder's manifest
 *     for Antigravity; `agy plugin install` copies the folder, so a stale version there misreports the install)
 *   - plugins/claude-code/.../.github/plugin/plugin.json       → MUST track (#410: the same plugin folder's manifest
 *     for GitHub Copilot, which prefers it to the others; `copilot plugin list` reports its version)
 *   - plugins/openclaw/reaction-producer/                     → intentionally EXCLUDED (#201 PR 2: bot-side sidecar,
 *     no manifest; producer ↔ server compatibility rides the additive-only /api/reaction OpenAPI contract, no version pinning)
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, resolve } from 'node:path';

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const versionOf = (rel) => JSON.parse(readFileSync(resolve(repoRoot, rel), 'utf8')).version;

test('version drift gate: claude-code plugin manifest tracks server/package.json', () => {
  const server = versionOf('server/package.json');
  const ccPlugin = versionOf('plugins/claude-code/universal-memory/.claude-plugin/plugin.json');
  assert.equal(
    ccPlugin,
    server,
    `claude-code plugin.json version (${ccPlugin}) must equal server/package.json (${server}). ` +
    `Bump it on every release — this gate mechanizes the #86 / v1.2 release-audit finding.`,
  );
});

test('version drift gate: antigravity plugin manifest tracks server/package.json', () => {
  const server = versionOf('server/package.json');
  const agyPlugin = versionOf('plugins/claude-code/universal-memory/.antigravity-plugin/plugin.json');
  assert.equal(
    agyPlugin,
    server,
    `antigravity plugin.json version (${agyPlugin}) must equal server/package.json (${server}). ` +
    `It sits beside .claude-plugin/plugin.json in the same folder; bump both on every release.`,
  );
});

test('version drift gate: GitHub Copilot plugin manifest tracks server/package.json', () => {
  const server = versionOf('server/package.json');
  const copPlugin = versionOf('plugins/claude-code/universal-memory/.github/plugin/plugin.json');
  assert.equal(
    copPlugin,
    server,
    `GitHub Copilot plugin.json version (${copPlugin}) must equal server/package.json (${server}). ` +
    `It sits in the same plugin folder as .claude-plugin/plugin.json; bump both on every release.`,
  );
});

test('version drift gate: marketplace.json plugin entry tracks server/package.json', () => {
  const server = versionOf('server/package.json');
  const marketplace = JSON.parse(
    readFileSync(resolve(repoRoot, '.claude-plugin/marketplace.json'), 'utf8'),
  );
  const entry = marketplace.plugins.find((p) => p.name === 'universal-memory');
  assert.ok(entry, 'marketplace.json must list the universal-memory plugin');
  assert.equal(
    entry.version,
    server,
    `marketplace.json universal-memory entry version (${entry?.version}) must equal ` +
    `server/package.json (${server}) — a stale marketplace entry advertises the wrong release to installers.`,
  );
});
