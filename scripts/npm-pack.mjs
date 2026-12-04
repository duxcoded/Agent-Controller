// Packs the npm packages for the `pygg-sync` command: the launcher @pygg-sync/cli and one platform package holding the
// native programs (pygg-sync, pygg-sync-agent, pygg-sync-hook). Nothing is published here (packages/npm/PUBLISHING.md).
//
//   node scripts/npm-pack.mjs [--bin DIR] [--out DIR]
//
// DIR defaults to native/target/release. The platform package is generated in OUT/stage/<platform>, so binaries are
// never committed. The launcher's optionalDependencies must name exactly the platforms below at its own version.
import { execSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { DESK_PROGRAMS } from './build-native.mjs';

export const PLATFORMS = { 'win32-x64': { os: 'win32', cpu: 'x64', suffix: '.exe' } };
export const PROGRAMS = ['pygg-sync', 'pygg-sync-agent', 'pygg-sync-hook'];

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const launcherDir = join(root, 'packages/npm/cli');

export function manifest(platform, version) {
  const p = PLATFORMS[platform];
  return {
    name: `@pygg-sync/${platform}`, version,
    description: `Native Pygg Sync programs for ${platform}, used by @pygg-sync/cli. Developer preview, unsigned.`,
    license: 'UNLICENSED', os: [p.os], cpu: [p.cpu], files: ['bin/'], preferUnplugged: true,
  };
}
export function checkVersions(launcher) {
  const wanted = Object.keys(PLATFORMS).map(p => `@pygg-sync/${p}`).sort();
  const named = Object.keys(launcher.optionalDependencies ?? {}).sort();
  if (JSON.stringify(wanted) !== JSON.stringify(named)) throw Error(`optionalDependencies must be exactly ${wanted.join(', ')}`);
  for (const [name, v] of Object.entries(launcher.optionalDependencies)) if (v !== launcher.version) throw Error(`${name} ${v} must equal ${launcher.version}`);
}

function main() {
  const args = process.argv.slice(2);
  const flag = n => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : undefined; };
  const out = resolve(flag('--out') ?? join(root, 'dist/npm'));
  const binDir = resolve(flag('--bin') ?? join(root, 'native/target/release'));
  const launcher = JSON.parse(readFileSync(join(launcherDir, 'package.json'), 'utf8'));
  checkVersions(launcher);
  const platform = `${process.platform}-${process.arch}`;
  const p = PLATFORMS[platform];
  if (!p) throw Error(`no npm platform package defined for ${platform}`);
  const stage = join(out, 'stage', platform);
  rmSync(stage, { recursive: true, force: true }); mkdirSync(join(stage, 'bin'), { recursive: true });
  // On Windows the remote desktop programs ship too; the agent and CLI only accept the builds they were pinned to.
  for (const name of [...PROGRAMS, ...(process.platform === 'win32' ? DESK_PROGRAMS : [])]) {
    const src = join(binDir, name + p.suffix);
    if (!existsSync(src)) throw Error(`missing ${src}; build with npm run native:build`);
    copyFileSync(src, join(stage, 'bin', name + p.suffix));
  }
  writeFileSync(join(stage, 'package.json'), JSON.stringify(manifest(platform, launcher.version), null, 2) + '\n');
  writeFileSync(join(stage, 'README.md'), `Native programs for @pygg-sync/cli on ${platform}. Install @pygg-sync/cli instead.\n`);
  mkdirSync(out, { recursive: true });
  for (const dir of [stage, launcherDir]) {
    console.log(join(out, execSync(`npm pack --pack-destination "${out}"`, { cwd: dir, encoding: 'utf8' }).trim().split('\n').pop().trim()));
  }
}
if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { main(); } catch (e) { console.error(`npm-pack: ${e.message}`); process.exit(1); }
}
