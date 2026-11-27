import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import { checkVersions, manifest, PLATFORMS } from '../scripts/npm-pack.mjs';
const require = createRequire(import.meta.url);
const launcher = require('../packages/npm/cli/bin/pygg-sync.js');
const pkg = JSON.parse(readFileSync(new URL('../packages/npm/cli/package.json', import.meta.url), 'utf8'));

test('launcher targets published platforms and refuses relative overrides', () => {
  assert.deepEqual(launcher.target('win32', 'x64'), { name: 'win32-x64', exe: 'pygg-sync.exe', pkg: '@pygg-sync/win32-x64', unsupported: null });
  assert.match(launcher.target('linux', 'x64').unsupported, /not published|No native build/);
  assert.equal(launcher.candidates(launcher.target('win32', 'x64'), { PYGG_SYNC_CLI: 'pygg-sync.exe' })[0].program, null);
  const resolved = launcher.candidates(launcher.target('win32', 'x64'), {}, () => 'C:/m/@pygg-sync/win32-x64/package.json');
  assert.match(resolved[0].program.replaceAll('\\', '/'), /@pygg-sync\/win32-x64\/bin\/pygg-sync\.exe$/);
  assert.match(launcher.notFound(launcher.target('win32', 'x64'), {}).join('\n'), /npm install -g @pygg-sync\/cli/);
});
test('package versions and platform manifests stay in lockstep', () => {
  assert.doesNotThrow(() => checkVersions(pkg));
  assert.throws(() => checkVersions({ ...pkg, optionalDependencies: { '@pygg-sync/win32-x64': '9.9.9' } }));
  assert.deepEqual(Object.keys(PLATFORMS), launcher.PLATFORMS);
  const m = manifest('win32-x64', pkg.version);
  assert.equal(m.name, '@pygg-sync/win32-x64'); assert.deepEqual(m.os, ['win32']); assert.equal(m.version, pkg.version);
});
