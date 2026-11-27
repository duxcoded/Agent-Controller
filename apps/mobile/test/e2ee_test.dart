import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';
import 'package:pygg_sync/core/e2ee/key_store.dart';

/// Shared with the Rust tests (native/e2ee/tests): never edit to make Dart pass.
final Map<String, dynamic> vectors = jsonDecode(File('../../tests/fixtures/e2ee-vectors.json').readAsStringSync()) as Map<String, dynamic>;
Uint8List h(Object? v) => hexBytes(v as String);
String hx(List<int> b) => hexString(b);
Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));

Matcher throwsE2ee(E2eeErrorKind kind) => throwsA(E2eeError(kind));

void main() {
  group('RFC 9180 A.1 (DHKEM(X25519), HKDF-SHA256, AES-128-GCM, base)', () {
    final v = vectors['hpke_rfc9180_a1_base'] as Map<String, dynamic>;
    test('derived key pairs, encap, key schedule, seals and export', () async {
      final (skE, pkE) = await Hpke.deriveKeyPair(h(v['ikmE']));
      final (skR, pkR) = await Hpke.deriveKeyPair(h(v['ikmR']));
      expect(hx(skE), v['skEm']);
      expect(hx(pkE), v['pkEm']);
      expect(hx(skR), v['skRm']);
      expect(hx(pkR), v['pkRm']);

      final (enc, ctx, shared) = await Hpke.setupBaseSWith(pkR, h(v['info']), skE);
      expect(hx(enc), v['enc']);
      expect(hx(shared), v['shared_secret']);
      expect(hx(ctx.key), v['key']);
      expect(hx(ctx.baseNonce), v['base_nonce']);
      expect(hx(ctx.exporterSecret), v['exporter_secret']);

      final receiver = await Hpke.setupBaseR(enc, skR, h(v['info']));
      for (final e in (v['encryptions'] as List).cast<Map<String, dynamic>>()) {
        final seq = e['seq'] as int;
        expect(hx(await ctx.seal(seq, h(e['aad']), h(e['pt']))), e['ct'], reason: 'seq $seq');
        expect(hx(await receiver.open(seq, h(e['aad']), h(e['ct']))), e['pt']);
      }
      for (final x in (v['exports'] as List).cast<Map<String, dynamic>>()) {
        expect(hx(await ctx.export(h(x['context']), x['length'] as int)), x['value']);
      }
    });
  });

  test('RFC 8032 test 1 (Ed25519)', () async {
    final v = vectors['ed25519_rfc8032_test1'] as Map<String, dynamic>;
    final keys = E2eeKeys.fromBytes([...List.filled(32, 1), ...h(v['secret'])]);
    expect(hx((await keys.public()).ed25519), v['public']);
    final sig = await keys.sign(h(v['message']));
    expect(hx(sig), v['signature']);
    await verify(h(v['public']), h(v['message']), sig);
  });

  test('pygg_sync_v1 vectors reproduce byte for byte', () async {
    final v = vectors['pygg_sync_v1'] as Map<String, dynamic>;
    final f = v['frame'] as Map<String, dynamic>;
    expect(hx(frame(f['label'] as String, [for (final x in f['fields_hex'] as List) h(x)])), f['out']);

    final m = v['pair_mac'] as Map<String, dynamic>;
    expect(hx(await pairMac(h(m['secret']), h(m['transcript']))), m['mac']);
    expect(await pairMacOk(h(m['secret']), h(m['transcript']), h(m['mac'])), isTrue);

    final x = v['box'] as Map<String, dynamic>;
    final (epoch, seq) = (x['epoch'] as int, x['seq'] as int);
    expect(hx(await sealBox(h(x['key']), epoch, seq, h(x['aad']), h(x['pt']))), x['ct']);
    expect(hx(await openBox(h(x['key']), epoch, seq, h(x['aad']), h(x['ct']))), x['pt']);

    final p = v['pad'] as Map<String, dynamic>;
    expect(hx(pad(h(p['in']), p['bucket'] as int)), p['out']);
    expect(hx(unpad(h(p['out']))), p['in']);

    final k = v['keys'] as Map<String, dynamic>;
    final keys = E2eeKeys.fromBytes(h(k['secret']));
    final pub = await keys.public();
    expect(hx(pub.x25519), k['x25519']);
    expect(hx(pub.ed25519), k['ed25519']);
    expect(await fingerprint(pub), k['fingerprint']);

    final w = v['wrap'] as Map<String, dynamic>;
    final (skR, pkR) = await Hpke.deriveKeyPair(h(w['ikmR']));
    expect(hx(await Hpke.open(skR, h(w['info']), const [], h(w['sealed']))), w['content_key']);
    // Sealing with the vector's ephemeral key gives the same bytes.
    final (skE, _) = await Hpke.deriveKeyPair(h(w['ikmE']));
    final (enc, ctx, _) = await Hpke.setupBaseSWith(pkR, h(w['info']), skE);
    expect(hx([...enc, ...await ctx.seal(0, const [], h(w['content_key']))]), w['sealed']);
  });

  test('seal and open bind info, aad and recipient', () async {
    final pc = await E2eeKeys.generate();
    final other = await E2eeKeys.generate();
    final pk = (await pc.public()).x25519;
    final sealed = await Hpke.seal(pk, b('info'), b('aad'), b('run tests'));
    expect(await pc.open(b('info'), b('aad'), sealed), b('run tests'));
    await expectLater(pc.open(b('other'), b('aad'), sealed), throwsE2ee(E2eeErrorKind.open), reason: 'info is bound');
    await expectLater(pc.open(b('info'), b('other'), sealed), throwsE2ee(E2eeErrorKind.open), reason: 'aad is bound');
    await expectLater(other.open(b('info'), b('aad'), sealed), throwsE2ee(E2eeErrorKind.open), reason: 'only the recipient opens');
    final flipped = Uint8List.fromList(sealed)..[sealed.length - 1] ^= 1;
    await expectLater(pc.open(b('info'), b('aad'), flipped), throwsE2ee(E2eeErrorKind.open));
    await expectLater(pc.open(b('info'), b('aad'), sealed.sublist(0, 20)), throwsE2ee(E2eeErrorKind.input));
    expect(hx(sealed), isNot(hx(await Hpke.seal(pk, b('info'), b('aad'), b('run tests')))), reason: 'fresh ephemeral key each time');
  });

  test('low-order keys are refused', () async {
    await expectLater(Hpke.seal(Uint8List(32), const [], const [], b('x')), throwsE2ee(E2eeErrorKind.key));
    final pc = await E2eeKeys.generate();
    await expectLater(pc.open(const [], const [], Uint8List(64)), throwsE2ee(E2eeErrorKind.key));
  });

  test('signatures cover every framed field', () async {
    final phone = await E2eeKeys.generate();
    final msg = frame('pygg-sync cmd-sig v1', [b('device'), b('command'), b('start')]);
    final sig = await phone.sign(msg);
    final pk = (await phone.public()).ed25519;
    await verify(pk, msg, sig);
    await expectLater(verify(pk, frame('pygg-sync cmd-sig v1', [b('devicecommand'), b(''), b('start')]), sig), throwsA(isA<E2eeError>()));
    await expectLater(verify(pk, frame('pygg-sync hb-sig v1', [b('device'), b('command'), b('start')]), sig), throwsA(isA<E2eeError>()), reason: 'labels separate purposes');
    await expectLater(verify((await (await E2eeKeys.generate()).public()).ed25519, msg, sig), throwsA(isA<E2eeError>()));
    await expectLater(verify(pk, msg, sig.sublist(0, 63)), throwsE2ee(E2eeErrorKind.signature));
    // Small-order keys and S ≥ L are refused (verify_strict).
    await expectLater(verify(hexBytes('0100000000000000000000000000000000000000000000000000000000000000'), msg, sig), throwsE2ee(E2eeErrorKind.key));
    final bigS = Uint8List.fromList(sig)..setRange(32, 64, List.filled(32, 0xff));
    await expectLater(verify(pk, msg, bigS), throwsE2ee(E2eeErrorKind.signature));
  });

  test('pairing MAC needs the QR secret', () async {
    final t = frame('pygg-sync pair v1', [b('device'), b('keys')]);
    final tag = await pairMac(b('secret from the QR'), t);
    expect(await pairMacOk(b('secret from the QR'), t, tag), isTrue);
    expect(await pairMacOk(b('guess'), t, tag), isFalse);
    expect(await pairMacOk(b('secret from the QR'), frame('pygg-sync pair v1', [b('device'), b('other keys')]), tag), isFalse);
    expect(await pairMacOk(b('secret from the QR'), t, tag.sublist(0, 31)), isFalse);
  });

  test('boxes are bound to epoch and seq', () async {
    final key = await contentKey();
    expect(key.length, 16);
    final ct = await sealBox(key, 1, 7, b('aad'), b('state'));
    expect(await openBox(key, 1, 7, b('aad'), ct), b('state'));
    await expectLater(openBox(key, 1, 8, b('aad'), ct), throwsE2ee(E2eeErrorKind.open), reason: 'replayed under another seq');
    await expectLater(openBox(key, 2, 7, b('aad'), ct), throwsE2ee(E2eeErrorKind.open));
    await expectLater(openBox(await contentKey(), 1, 7, b('aad'), ct), throwsE2ee(E2eeErrorKind.open));
  });

  test('padding hides length within a bucket', () {
    for (final n in [0, 1, 254, 255, 256, 1000]) {
      final data = Uint8List(n);
      final p = pad(data, 256);
      expect(p.length % 256, 0);
      expect(p.length, greaterThan(n));
      expect(unpad(p), data);
    }
    expect(() => unpad([0, 0, 0]), throwsE2ee(E2eeErrorKind.input));
    expect(() => unpad([1, 2, 0]), throwsE2ee(E2eeErrorKind.input));
  });

  test('keys round-trip through the vault bytes', () async {
    final k = await E2eeKeys.generate();
    final back = E2eeKeys.fromBytes(k.toBytes());
    expect(await back.public(), await k.public());
    expect(() => E2eeKeys.fromBytes(Uint8List(63)), throwsE2ee(E2eeErrorKind.key));
    final fp = await fingerprint(await k.public());
    expect(fp.length, 23);
    expect(fp.split(' ').every((g) => RegExp(r'^\d{5}$').hasMatch(g)), isTrue);
  });

  test('the key store keeps one key pair and never replaces readable keys', () async {
    FlutterSecureStorage.setMockInitialValues({});
    const store = E2eeKeyStore();
    expect(await store.load(), isNull);
    final first = await store.loadOrCreate();
    final again = await store.loadOrCreate();
    expect(await again.public(), await first.public());
    expect((await store.load())!.toBytes(), first.toBytes());
    await store.delete();
    expect(await store.load(), isNull);
  });
}
