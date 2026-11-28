import {readFileSync} from 'node:fs';
import {isAbsolute} from 'node:path';
import {RemoteStore} from './store.mjs';
import {parseEnrollment} from './auth.mjs';
import {Pairing} from './pairing.mjs';
import {DevicePairing} from './device-pairing.mjs';
import {normalizeOrigin,pairingPayload,devicePayload,deviceConnectionCode} from './pairing-qr.mjs';
const [action,id,...extra]=process.argv.slice(2);
const config=process.env.PYGG_SYNC_ENROLLMENT_FILE,db=process.env.PYGG_SYNC_REMOTE_DB;
if(!config||!db||!isAbsolute(config)||!isAbsolute(db)||extra.length)throw Error('Set absolute enrollment/database paths; use issue|qr HTTPS_ORIGIN|list|revoke ID|cancel|device HTTPS_ORIGIN|device-list|device-revoke DEVICE_ID|device-cancel');
process.umask(0o077);
const entries=parseEnrollment(JSON.parse(readFileSync(config,'utf8')));
const store=new RemoteStore(db);
try{
  const pairing=new Pairing(store.db,{staticViewerCount:entries.filter(e=>e.role==='viewer').length});
  const devices=new DevicePairing(store.db,{staticDeviceIds:entries.filter(e=>e.role==='device').map(e=>e.id)});
  let result;
  if(action==='qr'&&id){
    const origin=normalizeOrigin(id);
    const {default:QR}=await import('qrcode');
    const grant=pairing.issue();
    console.log(await QR.toString(pairingPayload(origin,grant),{type:'terminal',small:true}));
    console.log('Expires: '+new Date(grant.expiresAt).toISOString()+' · private, one-time viewer grant');
  }else if(action==='device'&&id){
    const origin=normalizeOrigin(id);
    const {default:QR}=await import('qrcode');
    const grant=devices.issue();
    console.log(await QR.toString(devicePayload(origin,grant),{type:'terminal',small:true}));
    console.log('Connection code (paste into Pygg Sync on the PC):');
    console.log(deviceConnectionCode(origin,grant));
    console.log('Expires: '+new Date(grant.expiresAt).toISOString()+' · private, one-time device-write grant');
  }else if(action==='device-list'&&!id)result=devices.list();
  else if(action==='device-revoke'&&id)result={revoked:devices.revoke(id)};
  // Only the administrator's own (untenanted) codes; a hosted relay's accounts keep theirs.
  else if(action==='device-cancel'&&!id)result={cancelled:devices.cancelPending(null)};
  else if(action==='issue'&&!id)result=pairing.issue();
  else if(action==='list'&&!id)result=pairing.list();
  else if(action==='revoke'&&id)result={revoked:pairing.revoke(id)};
  else if(action==='cancel'&&!id)result={cancelled:pairing.cancelPending(null)};
  else throw Error('Use issue|qr HTTPS_ORIGIN|list|revoke ID|cancel|device HTTPS_ORIGIN|device-list|device-revoke DEVICE_ID|device-cancel');
  if(result!==undefined)console.log(JSON.stringify(result,null,2));
}finally{store.close();}
