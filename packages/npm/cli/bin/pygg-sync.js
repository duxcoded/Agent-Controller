#!/usr/bin/env node
// `pygg-sync` from npm (@pygg-sync/cli): finds the native `pygg-sync` program for this computer in the matching
// platform package (an optional dependency npm installs only on that platform) and runs it with the same arguments,
// standard input/output and exit code. `PYGG_SYNC_CLI` (an absolute path) overrides it; `--launcher-info` says which
// program would run. Modeled on how esbuild and Biome ship native binaries.
'use strict';

const { spawn } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');

/** Platforms a native build is published for, by npm's `<os>-<cpu>` name. */
const PLATFORMS = ['win32-x64'];
const INSTALL = 'npm install -g @pygg-sync/cli@dev';

function target(platform = process.platform, arch = process.arch) {
  const name = `${platform}-${arch}`;
  const exe = platform === 'win32' ? 'pygg-sync.exe' : 'pygg-sync';
  const pkg = `@pygg-sync/${name}`;
  const unsupported = PLATFORMS.includes(name)
    ? null
    : `No native build is published for ${name} yet (available: ${PLATFORMS.join(', ')}). macOS and Linux are planned.`;
  return { name, exe, pkg, unsupported };
}

function candidates(t, env = process.env, resolve = require.resolve) {
  if (env.PYGG_SYNC_CLI) {
    // Only a full path: a relative one would run whatever program of that name is in the current folder.
    return [{ source: 'PYGG_SYNC_CLI', program: path.isAbsolute(env.PYGG_SYNC_CLI) ? env.PYGG_SYNC_CLI : null }];
  }
  let program = null;
  try {
    program = path.join(path.dirname(resolve(`${t.pkg}/package.json`)), 'bin', t.exe);
  } catch {
    // Not installed: another platform, or optional dependencies were omitted.
  }
  return [{ source: `the package ${t.pkg}`, program }];
}

function notFound(t, env = process.env) {
  if (env.PYGG_SYNC_CLI) {
    return path.isAbsolute(env.PYGG_SYNC_CLI)
      ? [`pygg-sync: PYGG_SYNC_CLI points to a program that is not there: ${env.PYGG_SYNC_CLI}`]
      : [`pygg-sync: PYGG_SYNC_CLI must be a full path, not "${env.PYGG_SYNC_CLI}".`];
  }
  if (t.unsupported) return [`pygg-sync: ${t.unsupported}`];
  return [
    `pygg-sync: the native program for ${t.name} (${t.pkg}) is not installed.`,
    'npm installs it as an optional dependency; it is skipped with --omit=optional. Reinstall with:',
    `  ${INSTALL}`,
  ];
}

function main() {
  const t = target();
  const list = candidates(t);
  const found = list.find(c => c.program && fs.existsSync(c.program));
  if (process.argv[2] === '--launcher-info') {
    console.log(`@pygg-sync/cli ${require('../package.json').version} on ${t.name}${t.unsupported ? ` (${t.unsupported})` : ''}`);
    for (const c of list) console.log(`  ${c === found ? '*' : ' '} ${c.source}: ${c.program || '-'}`);
    process.exit(0);
  }
  if (!found) {
    console.error(notFound(t).join('\n'));
    process.exit(1);
  }
  if (process.platform !== 'win32') {
    try { fs.accessSync(found.program, fs.constants.X_OK); } catch { try { fs.chmodSync(found.program, 0o755); } catch { /* reported by spawn */ } }
  }
  const child = spawn(found.program, process.argv.slice(2), { stdio: 'inherit', windowsHide: true });
  process.on('SIGINT', () => {});
  for (const signal of ['SIGTERM', 'SIGHUP']) process.on(signal, () => { try { child.kill(signal); } catch { /* ended */ } });
  child.on('error', e => { console.error(`pygg-sync: could not start ${found.program}: ${e.message}`); process.exit(1); });
  child.on('exit', (code, signal) => {
    if (signal) { process.removeAllListeners(signal); process.kill(process.pid, signal); return; }
    process.exit(code ?? 1);
  });
}

if (require.main === module) main();

module.exports = { PLATFORMS, target, candidates, notFound };
