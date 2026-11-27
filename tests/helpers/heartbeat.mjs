// Minimal heartbeat client for relay tests (the PC agent itself is native: native/agent/src/relay.rs).
import {hostname} from 'node:os';
import {parseHeartbeat,PROTOCOL_VERSION} from '../../packages/protocol/src/index.mjs';
export async function sendHeartbeat({server,token,deviceId,name=hostname(),providers,sessions}){
  const url=new URL(server);
  if(url.protocol!=='http:'||url.hostname!=='127.0.0.1') throw new Error('tests use loopback HTTP only');
  const heartbeat=parseHeartbeat({protocol:PROTOCOL_VERSION,deviceId,name,platform:process.platform,providers,...(sessions===undefined?{}:{sessions})});
  const res=await fetch(new URL('/v1/devices/heartbeat',url),{method:'POST',headers:{authorization:'Bearer '+token,'content-type':'application/json'},body:JSON.stringify(heartbeat),signal:AbortSignal.timeout(5000),redirect:'error'});
  if(!res.ok) throw new Error('Heartbeat rejected: '+res.status);
  return res.json();
}
