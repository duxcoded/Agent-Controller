import test from 'node:test';
import assert from 'node:assert/strict';
import {normalizeOrigin,pairingPayload} from '../apps/server/src/remote/pairing-qr.mjs';
test('pairing QR has only viewer grant and trusted origin',()=>{
  const code='a'.repeat(64);
  assert.deepEqual(JSON.parse(pairingPayload('https://sync.example.com/',{code,scope:'viewer'})),{version:1,kind:'pygg-sync-viewer',origin:'https://sync.example.com',code});
  for(const url of ['http://sync.example.com','https://user@sync.example.com','https://sync.example.com/path','https://sync.example.com/?','https://sync.example.com/#','https://sync.example.com\\evil']){
    assert.throws(()=>normalizeOrigin(url));
  }
  assert.throws(()=>pairingPayload('https://sync.example.com',{code,scope:'device'}));
});
