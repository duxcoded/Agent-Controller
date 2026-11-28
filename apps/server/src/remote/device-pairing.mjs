import {createHash,randomBytes} from 'node:crypto';
const HEX=/^[a-f0-9]{64}$/;
export const DEVICE_UUID=/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
/** Optional tenant label: null on a self-hosted relay; a hosted multi-account relay sets one per account. */
export const TENANT=/^[A-Za-z0-9_-]{1,64}$/;
export function checkTenant(tenant){if(tenant!==null&&(typeof tenant!=='string'||!TENANT.test(tenant)))throw Error('invalid tenant');return tenant;}
const sha=value=>createHash('sha256').update(value).digest('hex');
const mint=()=>randomBytes(32).toString('hex');
const TTL=5*60*1000,MAX_DEVICES=100;
// One-time device-write grants. Only SHA-256 digests of codes and tokens are persisted.
// Limits count per tenant; static enrollment devices belong to the null tenant.
export class DevicePairing {
  constructor(db,{staticDeviceIds=[],maxDevices=MAX_DEVICES}={}){this.db=db;this.staticIds=new Set(staticDeviceIds);this.maxDevices=maxDevices;}
  transaction(fn){
    this.db.exec('BEGIN IMMEDIATE');
    try{const result=fn();this.db.exec('COMMIT');return result;}
    catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  pairedCount(tenant=null){return this.db.prepare('SELECT count(*) AS n FROM paired_devices WHERE tenant IS ?').get(tenant).n;}
  staticCount(tenant){return tenant===null?this.staticIds.size:0;}
  issue(now=Date.now(),{tenant=null,maxDevices=this.maxDevices}={}){
    checkTenant(tenant);
    return this.transaction(()=>{
      this.db.prepare('DELETE FROM device_grants WHERE expires_at<=?').run(now);
      const pending=this.db.prepare('SELECT count(*) AS n FROM device_grants WHERE tenant IS ?').get(tenant).n;
      if(this.pairedCount(tenant)+this.staticCount(tenant)+pending>=maxDevices)throw Error('device_limit');
      const code=mint(),expiresAt=now+TTL;
      this.db.prepare('INSERT INTO device_grants(hash,issued_at,expires_at,tenant) VALUES(?,?,?,?)').run(sha(code),now,expiresAt,tenant);
      return {code,expiresAt,scope:'device'};
    });
  }
  // Returns grant, null (invalid/expired/limit) or {error:'device_exists'} (grant kept).
  claim(code,deviceId,now=Date.now()){
    if(typeof code!=='string'||!HEX.test(code)||typeof deviceId!=='string'||!DEVICE_UUID.test(deviceId))return null;
    return this.transaction(()=>{
      const hash=sha(code);
      const grant=this.db.prepare('SELECT expires_at,tenant FROM device_grants WHERE hash=?').get(hash);
      if(!grant||grant.expires_at<=now)return null;
      const tenant=grant.tenant??null;
      if(this.staticIds.has(deviceId)||this.db.prepare('SELECT 1 FROM paired_devices WHERE device_id=?').get(deviceId))return {error:'device_exists'};
      if(this.pairedCount(tenant)+this.staticCount(tenant)>=this.maxDevices)return null;
      const token=mint();
      this.db.prepare('INSERT INTO paired_devices(device_id,hash,created_at,tenant) VALUES(?,?,?,?)').run(deviceId,sha(token),now,tenant);
      this.db.prepare('DELETE FROM device_grants WHERE hash=?').run(hash);
      // Remember which code connected this PC for a while (a dashboard waiting on its code asks).
      this.db.prepare('DELETE FROM device_claims WHERE claimed_at<?').run(now-3600000);
      this.db.prepare('INSERT OR REPLACE INTO device_claims VALUES(?,?,?)').run(hash,deviceId,now);
      return {token,deviceId,scope:'device'};
    });
  }
  authenticate(header){
    if(typeof header!=='string'||!/^Bearer [a-f0-9]{64}$/.test(header))return null;
    const row=this.db.prepare('SELECT device_id,tenant FROM paired_devices WHERE hash=?').get(sha(header.slice(7)));
    return row?{role:'device',id:row.device_id,tenant:row.tenant??null}:null;
  }
  /** Tenant of a PC (null for static and self-hosted ones); undefined when the relay does not know it. */
  tenantOf(deviceId){
    if(this.staticIds.has(deviceId))return null;
    const row=this.db.prepare('SELECT tenant FROM paired_devices WHERE device_id=?').get(deviceId);
    return row?row.tenant??null:undefined;
  }
  // Read per request so revocation needs no restart. Without an argument: every PC on the relay
  // (maintenance). With a tenant (null included): only that tenant's PCs, which is what a phone may see.
  allowed(tenant){
    const all=tenant===undefined;
    const ids=new Set(all||tenant===null?this.staticIds:[]);
    const rows=all?this.db.prepare('SELECT device_id FROM paired_devices').all():this.db.prepare('SELECT device_id FROM paired_devices WHERE tenant IS ?').all(tenant);
    for(const row of rows)ids.add(row.device_id);
    return ids;
  }
  list(tenant){
    return tenant===undefined
      ?this.db.prepare('SELECT device_id AS deviceId,created_at AS createdAt FROM paired_devices ORDER BY created_at DESC,device_id').all()
      :this.db.prepare('SELECT device_id AS deviceId,created_at AS createdAt FROM paired_devices WHERE tenant IS ? ORDER BY created_at DESC,device_id').all(tenant);
  }
  /**
   * Is a phone login still used by a PC other than `exceptDevice` in its tenant? True when such a PC
   * lists it among its trusted phones, or sends no list at all (an older or unsigned PC that every
   * phone of the tenant may use). PCs that never reported do not count.
   */
  phoneUsedElsewhere(viewerId,exceptDevice){
    const tenant=this.db.prepare('SELECT tenant FROM paired_viewers WHERE id=?').get(viewerId)?.tenant??null;
    for(const id of this.allowed(tenant)){
      if(id===exceptDevice)continue;
      const row=this.db.prepare('SELECT heartbeat FROM devices WHERE device_id=?').get(id);
      if(!row)continue;
      let h;try{h=JSON.parse(row.heartbeat);}catch{return true;}
      if(!(h?.signed===true&&Array.isArray(h.viewers))||h.viewers.includes(viewerId))return true;
    }
    return false;
  }
  /** Phone logins this PC created that no other PC uses: they are signed out with it. */
  phonesLeavingWith(deviceId){
    return this.db.prepare('SELECT id FROM paired_viewers WHERE issued_by=?').all(deviceId).map(r=>r.id).filter(id=>!this.phoneUsedElsewhere(id,deviceId));
  }
  /**
   * Removes a PC's login and everything the relay kept for it: status, activity, commands, chats,
   * diffs, the pairing mailbox, decisions, Away, offline notices and unused phone codes it asked
   * for. Phone logins it created go too, unless another PC still uses them (phonesLeavingWith).
   * With `tenant`, only a PC of that tenant is removed. Returns true when a login was removed.
   */
  revoke(deviceId,{tenant}={}){
    if(typeof deviceId!=='string'||!DEVICE_UUID.test(deviceId))return false;
    const phones=this.phonesLeavingWith(deviceId);
    return this.transaction(()=>{
      const removed=(tenant===undefined
        ?this.db.prepare('DELETE FROM paired_devices WHERE device_id=?').run(deviceId)
        :this.db.prepare('DELETE FROM paired_devices WHERE device_id=? AND tenant IS ?').run(deviceId,tenant)).changes===1;
      if(removed&&!this.staticIds.has(deviceId)){
        for(const t of ['devices','activity','commands','diffs','transcripts','pair_requests','approval_decisions','device_away','offline_notices','device_claims','activity_trims'])this.db.prepare(`DELETE FROM ${t} WHERE device_id=?`).run(deviceId);
        this.db.prepare('DELETE FROM viewer_grants WHERE issued_by=?').run(deviceId);
        for(const id of phones){
          this.db.prepare('DELETE FROM push_registrations WHERE viewer_id=?').run(id);
          this.db.prepare('DELETE FROM paired_viewers WHERE id=?').run(id);
        }
      }
      return removed;
    });
  }
  /** Cancels unused PC codes of one tenant (null: the administrator's codes). */
  cancelPending(tenant=null){return Number(this.db.prepare('DELETE FROM device_grants WHERE tenant IS ?').run(tenant).changes);}
}
