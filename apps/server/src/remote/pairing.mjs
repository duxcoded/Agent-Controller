import {createHash,randomBytes,randomUUID} from 'node:crypto';
import {checkTenant} from './device-pairing.mjs';
const HEX=/^[a-f0-9]{64}$/;
const sha=value=>createHash('sha256').update(value).digest('hex');
const mint=()=>randomBytes(32).toString('hex');
const TTL=5*60*1000,MAX_VIEWERS=32;
// Phone logins. Limits count per tenant; static enrollment phones belong to the null tenant.
export class Pairing {
  constructor(db,{staticViewerCount=0,maxViewers=MAX_VIEWERS}={}){this.db=db;this.staticViewerCount=staticViewerCount;this.maxViewers=maxViewers;}
  transaction(fn){
    this.db.exec('BEGIN IMMEDIATE');
    try{const result=fn();this.db.exec('COMMIT');return result;}
    catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  staticCount(tenant){return tenant===null?this.staticViewerCount:0;}
  active(tenant){return this.db.prepare('SELECT count(*) AS n FROM paired_viewers WHERE tenant IS ?').get(tenant).n;}
  /** `issuedBy`: the PC whose "Add a phone" QR carries this code (null for an administrator's code).
   *  `tenant`: the phone login's tenant, the same as that PC's. */
  issue(now=Date.now(),issuedBy=null,{tenant=null,maxViewers=this.maxViewers}={}){
    checkTenant(tenant);
    return this.transaction(()=>{
      this.db.prepare('DELETE FROM viewer_grants WHERE expires_at<=?').run(now);
      const pending=this.db.prepare('SELECT count(*) AS n FROM viewer_grants WHERE tenant IS ?').get(tenant).n;
      if(this.active(tenant)+this.staticCount(tenant)+pending>=maxViewers)throw Error('viewer_limit');
      const code=mint(),expiresAt=now+TTL;
      this.db.prepare('INSERT INTO viewer_grants(hash,issued_at,expires_at,issued_by,tenant) VALUES(?,?,?,?,?)').run(sha(code),now,expiresAt,issuedBy,tenant);
      return {code,expiresAt,scope:'viewer'};
    });
  }
  claim(code,now=Date.now()){
    if(typeof code!=='string'||!HEX.test(code))return null;
    return this.transaction(()=>{
      const hash=sha(code);
      const grant=this.db.prepare('SELECT expires_at,issued_by,tenant FROM viewer_grants WHERE hash=?').get(hash);
      if(!grant||grant.expires_at<=now)return null;
      const tenant=grant.tenant??null;
      if(this.active(tenant)+this.staticCount(tenant)>=this.maxViewers)return null;
      const token=mint(),id='paired-'+randomUUID();
      this.db.prepare('INSERT INTO paired_viewers(id,hash,created_at,issued_by,tenant) VALUES(?,?,?,?,?)').run(id,sha(token),now,grant.issued_by??null,tenant);
      this.db.prepare('DELETE FROM viewer_grants WHERE hash=?').run(hash);
      return {token,viewerId:id,scope:'viewer'};
    });
  }
  authenticate(header){
    if(typeof header!=='string'||!/^Bearer [a-f0-9]{64}$/.test(header))return null;
    const row=this.db.prepare('SELECT id,tenant FROM paired_viewers WHERE hash=?').get(sha(header.slice(7)));
    return row?{role:'viewer',id:row.id,tenant:row.tenant??null}:null;
  }
  list(tenant){
    return tenant===undefined
      ?this.db.prepare('SELECT id,created_at AS createdAt FROM paired_viewers ORDER BY created_at DESC,id').all()
      :this.db.prepare('SELECT id,created_at AS createdAt,issued_by AS issuedBy FROM paired_viewers WHERE tenant IS ? ORDER BY created_at DESC,id').all(tenant);
  }
  /** With `tenant`, only a phone login of that tenant is removed. */
  revoke(id,{tenant}={}){
    if(typeof id!=='string'||!/^paired-[a-f0-9-]{36}$/.test(id))return false;
    return this.transaction(()=>{
      if(tenant!==undefined&&!this.db.prepare('SELECT 1 FROM paired_viewers WHERE id=? AND tenant IS ?').get(id,tenant))return false;
      this.db.prepare('DELETE FROM push_registrations WHERE viewer_id=?').run(id);
      return this.db.prepare('DELETE FROM paired_viewers WHERE id=?').run(id).changes===1;
    });
  }
  /** A PC signs out a phone login it created; never an administrator's or another PC's. */
  revokeIssuedBy(id,deviceId){
    const row=this.db.prepare('SELECT issued_by FROM paired_viewers WHERE id=?').get(id);
    return !!row&&row.issued_by===deviceId&&this.revoke(id);
  }
  /** Cancels unused phone codes of one tenant (null: the administrator's codes and a self-hosted relay's). */
  cancelPending(tenant=null){return Number(this.db.prepare('DELETE FROM viewer_grants WHERE tenant IS ?').run(tenant).changes);}
}
