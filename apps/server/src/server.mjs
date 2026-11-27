import { createServer } from 'node:http';
import { timingSafeEqual } from 'node:crypto';
import { parseHeartbeat, PROTOCOL_VERSION } from '../../../packages/protocol/src/index.mjs';

import {freshQuota} from '../../../packages/protocol/src/quota.mjs';
import { ageSessionSnapshot } from '../../../packages/protocol/src/session-snapshot.mjs';

const MAX_BODY = 32768;
const MAX_DEVICES = 100;
function equal(a,b) {
  const x = Buffer.from(a ?? ''), y = Buffer.from(b);
  return x.length === y.length && timingSafeEqual(x,y);
}
function respond(res, status, body) {
  res.writeHead(status, {'content-type':'application/json; charset=utf-8','cache-control':'no-store','x-content-type-options':'nosniff'});
  res.end(JSON.stringify(body));
}
async function readBody(req) {
  let size = 0; const chunks = [];
  for await (const chunk of req) {
    size += chunk.length;
    if (size > MAX_BODY) throw new Error('body_too_large');
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks).toString('utf8'));
}

// Single-user, in-memory, loopback development transport. Not a production auth model.
export function createRelay({token, now = Date.now, offlineAfter = 60_000} = {}) {
  if (typeof token !== 'string' || token.length < 32) throw new Error('A dev token of at least 32 characters is required');
  const devices = new Map();
  return createServer({requestTimeout:10000, headersTimeout:5000}, async (req,res) => {
    try {
      const path = req.url;
      if (req.method === 'GET' && path === '/health') return respond(res,200,{status:'ok',protocol:PROTOCOL_VERSION,mode:'development'});
      if (!equal(req.headers.authorization, 'Bearer '+token)) return respond(res,401,{error:'unauthorized'});
      if (req.method === 'POST' && path === '/v1/devices/heartbeat') {
        if (!req.headers['content-type']?.startsWith('application/json')) return respond(res,415,{error:'unsupported_media_type'});
        const heartbeat = parseHeartbeat(await readBody(req));
        if (!devices.has(heartbeat.deviceId) && devices.size >= MAX_DEVICES) return respond(res,429,{error:'device_limit'});
        devices.set(heartbeat.deviceId,{...heartbeat,lastSeen:now()});
        return respond(res,200,{accepted:true,protocol:PROTOCOL_VERSION});
      }
      if (req.method === 'GET' && path === '/v1/devices') {
        const timestamp=now();
        const data = [...devices.values()].map(d=>{
          const online=timestamp-d.lastSeen < offlineAfter;
          return {...d,quota:freshQuota(d.quota,{now:timestamp,deviceOnline:online}),online,...(d.sessions===undefined?{}:{sessions:ageSessionSnapshot(d.sessions,{now:timestamp,deviceOnline:online})})};
        });
        return respond(res,200,{devices:data,mode:'development'});
      }
      return respond(res,404,{error:'not_found'});
    } catch(error) {
      if (!res.headersSent && !res.destroyed) respond(res,error.message==='body_too_large'?413:400,{error:'invalid_request'});
    }
  });
}
