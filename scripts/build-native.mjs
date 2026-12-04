// Builds the native programs. On Windows it also builds the remote desktop programs and pins them:
//   pygg-sync-desk.exe      the session helper the agent starts (docs/remote-desktop)
//   pygg-sync-desk-svc.exe  the unlock service installed (elevated) by `pygg-sync desk unlock on`
// Their SHA-256 is compiled into the agent and the CLI (PYGG_DESK_HELPER_SHA256, PYGG_DESK_SVC_SHA256), so the
// agent only starts, and the CLI only installs as administrator, the exact files built here. The two files are
// copied next to the agent in the same release folder.
//
//   node scripts/build-native.mjs [--target <triple>]
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {copyFileSync,readFileSync} from 'node:fs';
import {join,resolve} from 'node:path';
import {fileURLToPath} from 'node:url';

const root=fileURLToPath(new URL('../',import.meta.url));
export const DESK_PROGRAMS=['pygg-sync-desk','pygg-sync-desk-svc'];

function cargo(args,env){
  const r=spawnSync('cargo',args,{stdio:'inherit',shell:false,env:{...process.env,...env}});
  if(r.status!==0)throw Error('cargo '+args.join(' ')+' failed');
}
const sha256=p=>createHash('sha256').update(readFileSync(p)).digest('hex');
const releaseDir=(targetDir,target)=>target?join(targetDir,target,'release'):join(targetDir,'release');

/// Windows only: builds the helper and the unlock service; returns their paths and the pins.
export function buildDesk(target){
  if(process.platform!=='win32')return null;
  const manifest=join(root,'native','desk','Cargo.toml');
  const targetDir=join(root,'native','desk','target');
  const t=target?['--target',target]:[];
  // The helper is the desk crate's binary without the spike's benchmark modes.
  cargo(['build','--release','--manifest-path',manifest,'--target-dir',targetDir,...t,'-p','pygg-sync-desk','--no-default-features','--bin','desk-bench']);
  cargo(['build','--release','--manifest-path',manifest,'--target-dir',targetDir,...t,'-p','pygg-sync-desk-secure','--bin','pygg-sync-desk-svc']);
  const dir=releaseDir(targetDir,target);
  const helper=join(dir,'pygg-sync-desk.exe');
  copyFileSync(join(dir,'desk-bench.exe'),helper);
  const svc=join(dir,'pygg-sync-desk-svc.exe');
  return {helper,svc,env:{PYGG_DESK_HELPER_SHA256:sha256(helper),PYGG_DESK_SVC_SHA256:sha256(svc)}};
}

/// Builds the main native workspace (pinned to the desk programs on Windows) and puts the desk programs
/// next to the agent. Returns the release folder.
export function buildNative(target){
  const desk=buildDesk(target);
  const targetDir=join(root,'native','target');
  cargo(['build','--release','--manifest-path',join(root,'native','Cargo.toml'),'--target-dir',targetDir,...(target?['--target',target]:[])],desk?.env??{});
  const out=releaseDir(targetDir,target);
  if(desk){
    copyFileSync(desk.helper,join(out,'pygg-sync-desk.exe'));
    copyFileSync(desk.svc,join(out,'pygg-sync-desk-svc.exe'));
    console.log('desk helper sha256 '+desk.env.PYGG_DESK_HELPER_SHA256);
    console.log('desk unlock service sha256 '+desk.env.PYGG_DESK_SVC_SHA256);
  }
  return out;
}

if(process.argv[1]&&resolve(process.argv[1])===fileURLToPath(import.meta.url)){
  const args=process.argv.slice(2);const i=args.indexOf('--target');
  try{console.log('built into '+buildNative(i>=0?args[i+1]:undefined));}catch(e){console.error('build-native: '+e.message);process.exit(1);}
}
