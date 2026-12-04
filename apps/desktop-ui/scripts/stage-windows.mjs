import {spawnSync} from 'node:child_process';
import {copyFileSync,mkdirSync,writeFileSync,statSync} from 'node:fs';
import {fileURLToPath} from 'node:url';
import {join} from 'node:path';
import {buildNative} from '../../../scripts/build-native.mjs';
if(process.platform!=='win32')throw Error('Windows installer staging requires Windows');
const root=fileURLToPath(new URL('../../../',import.meta.url));
const tauri=join(root,'apps','desktop-ui','src-tauri');
const rust=spawnSync('rustc',['-vV'],{encoding:'utf8',shell:false});
const target=rust.status===0?rust.stdout.match(/^host: (.+)$/m)?.[1].trim():null;
if(!target||!/^([a-z0-9_]+)-pc-windows-msvc$/.test(target))throw Error('Install native Windows MSVC Rust toolchain');
// Also builds the remote desktop helper and unlock service, pinned into the agent (scripts/build-native.mjs).
const release=buildNative(target);
const runtime=join(tauri,'runtime');mkdirSync(runtime,{recursive:true});
const resources={};
// pygg-sync.exe (the CLI) runs the remote desktop setup: desk on/allow, and unlock on, which needs the service next to it.
for(const name of ['pygg-sync-agent.exe','pygg-sync-hook.exe','pygg-sync.exe','pygg-sync-desk.exe','pygg-sync-desk-svc.exe']){
  const src=join(release,name);
  if(!statSync(src).isFile())throw Error('Missing native runtime binary');
  copyFileSync(src,join(runtime,name));resources['runtime/'+name]='runtime/'+name;
}
// Explicit target-native installer only. Never automatically publish/sign.
const config={bundle:{active:true,targets:['nsis'],resources,icon:['icons/icon.ico','icons/icon.png'],windows:{nsis:{installMode:'currentUser',installerHooks:'installer-hooks.nsh',installerIcon:'icons/icon.ico',headerImage:'installer/nsis-header.bmp',sidebarImage:'installer/nsis-sidebar.bmp'}}}};
writeFileSync(join(tauri,'tauri.windows.generated.json'),JSON.stringify(config,null,2)+'\n');
console.log('Runtime staged for '+target+'. Installer build is a local unsigned candidate.');
