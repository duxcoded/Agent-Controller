import {readFileSync,mkdirSync} from 'node:fs';
import {dirname,isAbsolute} from 'node:path';
import {RemoteStore} from './store.mjs';
import {parseEnrollment} from './auth.mjs';
// Push is a Cloud feature; the open-source relay ships without push.mjs.
const pushModule=await import('./push.mjs').catch(()=>null);
import {DevicePairing} from './device-pairing.mjs';
import {createRemoteRelay,turnFromEnv} from './server.mjs';
const config=process.env.PYGG_SYNC_ENROLLMENT_FILE,db=process.env.PYGG_SYNC_REMOTE_DB;
if(!config||!db||!isAbsolute(config)||!isAbsolute(db))throw Error('Set absolute enrollment and database paths');
const port=Number(process.env.PYGG_SYNC_REMOTE_PORT??8789);
if(!Number.isInteger(port)||port<1||port>65535)throw Error('Invalid port');
process.umask(0o077);
const enrollment=JSON.parse(readFileSync(config,'utf8'));
mkdirSync(dirname(db),{recursive:true,mode:0o700});
const store=new RemoteStore(db);
const pushEnabled=!!pushModule&&process.env.PYGG_SYNC_PUSH==='1';
const sender=pushEnabled?await pushModule.createFcmSender(process.env.PYGG_SYNC_FCM_PROJECT):null;
const devices=new DevicePairing(store.db,{staticDeviceIds:parseEnrollment(enrollment).filter(e=>e.role==='device').map(e=>e.id)});
const push=pushModule?new pushModule.PushRegistry(store.db):null;
let working=null,stopping=false;
const timer=sender?setInterval(()=>{
  if(stopping||working)return;
  try{store.markOffline(devices.allowed(),Date.now());}catch{console.error('Offline check failed');}
  working=push?.dispatch({send:sender,allowed:devices.allowed()}).catch(()=>console.error('Push dispatch failed')).finally(()=>{working=null;});
},5000):null;
timer?.unref();
// Without push, still record offline transitions for the activity feed.
const offlineTimer=sender?null:setInterval(()=>{if(!stopping)try{store.markOffline(devices.allowed(),Date.now());}catch{console.error('Offline check failed');}},15000);
offlineTimer?.unref();
const server=createRemoteRelay({enrollment,store,pushEnabled,sendPush:sender,turn:turnFromEnv(process.env)});
server.listen(port,'127.0.0.1',()=>console.log('Pygg Sync self-hosted relay listening on loopback; TLS proxy required'));
for(const signal of ['SIGINT','SIGTERM'])process.once(signal,()=>{stopping=true;if(timer)clearInterval(timer);server.close(async()=>{await working;store.close();process.exit(0);});setTimeout(()=>process.exit(1),12000).unref();});
