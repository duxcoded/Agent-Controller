import {createHash,randomBytes} from 'node:crypto';
const HEX=/^[a-f0-9]{64}$/;
export const DEVICE_UUID=/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const sha=value=>createHash('sha256').update(value).digest('hex');
const mint=()=>randomBytes(32).toString('hex');
const TTL=5*60*1000,MAX_DEVICES=100;
// One-time device-write grants. Only SHA-256 digests of codes and tokens are persisted.
export class DevicePairing {
  constructor(db,{staticDeviceIds=[]}={}){this.db=db;this.staticIds=new Set(staticDeviceIds);}
  transaction(fn){
    this.db.exec('BEGIN IMMEDIATE');
    try{const result=fn();this.db.exec('COMMIT');return result;}
    catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  pairedCount(){return this.db.prepare('SELECT count(*) AS n FROM paired_devices').get().n;}
  issue(now=Date.now()){
    return this.transaction(()=>{
      this.db.prepare('DELETE FROM device_grants WHERE expires_at<=?').run(now);
      const pending=this.db.prepare('SELECT count(*) AS n FROM device_grants').get().n;
      if(this.pairedCount()+this.staticIds.size+pending>=MAX_DEVICES)throw Error('device_limit');
      const code=mint(),expiresAt=now+TTL;
      this.db.prepare('INSERT INTO device_grants VALUES(?,?,?)').run(sha(code),now,expiresAt);
      return {code,expiresAt,scope:'device'};
    });
  }
  // Returns grant, null (invalid/expired/limit) or {error:'device_exists'} (grant kept).
  claim(code,deviceId,now=Date.now()){
    if(typeof code!=='string'||!HEX.test(code)||typeof deviceId!=='string'||!DEVICE_UUID.test(deviceId))return null;
    return this.transaction(()=>{
      const hash=sha(code);
      const grant=this.db.prepare('SELECT expires_at FROM device_grants WHERE hash=?').get(hash);
      if(!grant||grant.expires_at<=now)return null;
      if(this.staticIds.has(deviceId)||this.db.prepare('SELECT 1 FROM paired_devices WHERE device_id=?').get(deviceId))return {error:'device_exists'};
      if(this.pairedCount()+this.staticIds.size>=MAX_DEVICES)return null;
      const token=mint();
      this.db.prepare('INSERT INTO paired_devices VALUES(?,?,?)').run(deviceId,sha(token),now);
      this.db.prepare('DELETE FROM device_grants WHERE hash=?').run(hash);
      return {token,deviceId,scope:'device'};
    });
  }
  authenticate(header){
    if(typeof header!=='string'||!/^Bearer [a-f0-9]{64}$/.test(header))return null;
    const row=this.db.prepare('SELECT device_id FROM paired_devices WHERE hash=?').get(sha(header.slice(7)));
    return row?{role:'device',id:row.device_id}:null;
  }
  // Static enrollment devices plus currently paired devices; read per request so revocation needs no restart.
  allowed(){
    const ids=new Set(this.staticIds);
    for(const row of this.db.prepare('SELECT device_id FROM paired_devices').all())ids.add(row.device_id);
    return ids;
  }
  list(){return this.db.prepare('SELECT device_id AS deviceId,created_at AS createdAt FROM paired_devices ORDER BY created_at DESC,device_id').all();}
  revoke(deviceId){
    if(typeof deviceId!=='string'||!DEVICE_UUID.test(deviceId))return false;
    return this.transaction(()=>{
      const removed=this.db.prepare('DELETE FROM paired_devices WHERE device_id=?').run(deviceId).changes===1;
      if(removed&&!this.staticIds.has(deviceId)){
        this.db.prepare('DELETE FROM devices WHERE device_id=?').run(deviceId);
        this.db.prepare('DELETE FROM activity WHERE device_id=?').run(deviceId);
      }
      return removed;
    });
  }
  cancelPending(){return Number(this.db.prepare('DELETE FROM device_grants').run().changes);}
}
