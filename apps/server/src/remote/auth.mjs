import {createHash,timingSafeEqual,randomBytes} from 'node:crypto';
const sha=s=>createHash('sha256').update(s).digest('hex');
const UUID=/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const HASH=/^[a-f0-9]{64}$/;
export function newCredential(){const token=randomBytes(32).toString('hex');return {token,sha256:sha(token)};}
export function parseEnrollment(v){
  if(!v||typeof v!=='object'||Array.isArray(v)||Object.keys(v).length!==3||v.version!==1||!Array.isArray(v.devices)||!Array.isArray(v.viewers)||v.devices.length>100||v.viewers.length>32)throw Error('invalid enrollment');
  const seen=new Set(),ids=new Set(),entries=[];
  const add=(role,item)=>{
    const fields=role==='device'?['deviceId','sha256']:['id','sha256'];
    if(!item||typeof item!=='object'||Object.keys(item).length!==2||!fields.every(k=>Object.hasOwn(item,k))||typeof item.sha256!=='string'||!HASH.test(item.sha256)||seen.has(item.sha256))throw Error('invalid credential');
    const id=role==='device'?item.deviceId:item.id;
    if(typeof id!=='string'||(role==='device'?!UUID.test(id):!/^[a-zA-Z0-9_-]{1,64}$/.test(id))||ids.has(role+':'+id))throw Error('invalid identity');
    seen.add(item.sha256);ids.add(role+':'+id);entries.push({role,id,hash:Buffer.from(item.sha256,'hex')});
  };
  v.devices.forEach(x=>add('device',x));v.viewers.forEach(x=>add('viewer',x));
  return entries;
}
export function authenticate(entries,header){
  if(typeof header!=='string'||!/^Bearer [a-f0-9]{64}$/.test(header))return null;
  const digest=Buffer.from(sha(header.slice(7)),'hex');
  let match=null;
  for(const item of entries)if(timingSafeEqual(digest,item.hash))match={role:item.role,id:item.id};
  return match;
}
