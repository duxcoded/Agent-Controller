import {createHash,randomBytes,randomUUID} from 'node:crypto';
const HEX=/^[a-f0-9]{64}$/;
const sha=value=>createHash('sha256').update(value).digest('hex');
const mint=()=>randomBytes(32).toString('hex');
const TTL=5*60*1000;
export class Pairing {
  constructor(db,{staticViewerCount=0}={}){this.db=db;this.staticViewerCount=staticViewerCount;}
  transaction(fn){
    this.db.exec('BEGIN IMMEDIATE');
    try{const result=fn();this.db.exec('COMMIT');return result;}
    catch(e){this.db.exec('ROLLBACK');throw e;}
  }
  /** `issuedBy`: the PC whose "Add a phone" QR carries this code (null for an administrator's code). */
  issue(now=Date.now(),issuedBy=null){
    return this.transaction(()=>{
      this.db.prepare('DELETE FROM viewer_grants WHERE expires_at<=?').run(now);
      const active=this.db.prepare('SELECT count(*) AS n FROM paired_viewers').get().n;
      const pending=this.db.prepare('SELECT count(*) AS n FROM viewer_grants').get().n;
      if(active+this.staticViewerCount+pending>=32)throw Error('viewer_limit');
      const code=mint(),expiresAt=now+TTL;
      this.db.prepare('INSERT INTO viewer_grants(hash,issued_at,expires_at,issued_by) VALUES(?,?,?,?)').run(sha(code),now,expiresAt,issuedBy);
      return {code,expiresAt,scope:'viewer'};
    });
  }
  claim(code,now=Date.now()){
    if(typeof code!=='string'||!HEX.test(code))return null;
    return this.transaction(()=>{
      const hash=sha(code);
      const grant=this.db.prepare('SELECT expires_at,issued_by FROM viewer_grants WHERE hash=?').get(hash);
      if(!grant||grant.expires_at<=now)return null;
      if(this.db.prepare('SELECT count(*) AS n FROM paired_viewers').get().n+this.staticViewerCount>=32)return null;
      const token=mint(),id='paired-'+randomUUID();
      this.db.prepare('INSERT INTO paired_viewers(id,hash,created_at,issued_by) VALUES(?,?,?,?)').run(id,sha(token),now,grant.issued_by??null);
      this.db.prepare('DELETE FROM viewer_grants WHERE hash=?').run(hash);
      return {token,viewerId:id,scope:'viewer'};
    });
  }
  authenticate(header){
    if(typeof header!=='string'||!/^Bearer [a-f0-9]{64}$/.test(header))return null;
    const row=this.db.prepare('SELECT id FROM paired_viewers WHERE hash=?').get(sha(header.slice(7)));
    return row?{role:'viewer',id:row.id}:null;
  }
  list(){return this.db.prepare('SELECT id,created_at AS createdAt FROM paired_viewers ORDER BY created_at DESC,id').all();}
  revoke(id){
    if(typeof id!=='string'||!/^paired-[a-f0-9-]{36}$/.test(id))return false;
    return this.transaction(()=>{this.db.prepare('DELETE FROM push_registrations WHERE viewer_id=?').run(id);return this.db.prepare('DELETE FROM paired_viewers WHERE id=?').run(id).changes===1;});
  }
  /** A PC signs out a phone login it created; never an administrator's or another PC's. */
  revokeIssuedBy(id,deviceId){
    const row=this.db.prepare('SELECT issued_by FROM paired_viewers WHERE id=?').get(id);
    return !!row&&row.issued_by===deviceId&&this.revoke(id);
  }
  cancelPending(){return Number(this.db.prepare('DELETE FROM viewer_grants').run().changes);}
}
