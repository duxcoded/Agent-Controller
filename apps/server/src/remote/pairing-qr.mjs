// QR payload is structured text, not a navigable URL or deep link.
export function normalizeOrigin(input){
  if(typeof input!=='string'||input.length>512||/[\x00-\x20\x7f\\]/.test(input))throw Error('Invalid HTTPS origin');
  const url=new URL(input);
  if(url.protocol!=='https:'||!url.hostname||url.username||url.password||url.pathname!=='/'||input.includes('?')||input.includes('#'))throw Error('Trusted HTTPS origin required');
  return url.origin;
}
export function pairingPayload(origin,grant){
  const normalized=normalizeOrigin(origin);
  if(!grant||typeof grant.code!=='string'||!/^[a-f0-9]{64}$/.test(grant.code)||grant.scope!=='viewer')throw Error('Invalid grant');
  return JSON.stringify({version:1,kind:'pygg-sync-viewer',origin:normalized,code:grant.code});
}
// PC connection code: QR carries the JSON; the pasteable code is pygg-sync:1:<base64url(JSON)>.
export function devicePayload(origin,grant){
  const normalized=normalizeOrigin(origin);
  if(!grant||typeof grant.code!=='string'||!/^[a-f0-9]{64}$/.test(grant.code)||grant.scope!=='device')throw Error('Invalid grant');
  return JSON.stringify({version:1,kind:'device',origin:normalized,code:grant.code});
}
export function deviceConnectionCode(origin,grant){return 'pygg-sync:1:'+Buffer.from(devicePayload(origin,grant),'utf8').toString('base64url');}
