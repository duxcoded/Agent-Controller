import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/e2ee/desk.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart';

/// Shared with native/agent/src/desk.rs (test shared_vectors).
final Map<String, dynamic> v = jsonDecode(File('../../tests/fixtures/desk-vectors.json').readAsStringSync()) as Map<String, dynamic>;

Future<String> check(Map<String, dynamic> body, {String? offer, String perm = 'view', String? session, int? now, String? pc}) => verifyDeskAnswer(
      deviceId: v['device'] as String,
      pcEd25519: hexBytes(pc ?? v['pcEd25519'] as String),
      phoneEd25519: hexBytes(v['phoneEd25519'] as String),
      commandId: v['commandId'] as String,
      sessionId: session ?? v['sessionId'] as String,
      perm: perm,
      offer: offer ?? v['offer'] as String,
      body: body,
      now: now ?? v['now'] as int,
    );

void main() {
  test('every SDP case reads the same as on the PC', () {
    for (final c in (v['sdpCases'] as List).cast<Map<String, dynamic>>()) {
      final side = c['side'] == 'offer' ? DeskSide.offer : DeskSide.answer;
      if (c['ok'] == true) {
        expect(() => checkDeskSdp(c['sdp'] as String, side), returnsNormally);
      } else {
        expect(() => checkDeskSdp(c['sdp'] as String, side), throwsA(isA<DeskSdpError>().having((e) => e.reason, 'reason', c['error'])), reason: c['error'] as String);
      }
    }
  });

  test('the binding message is byte for byte the PC\'s', () async {
    final body = v['body'] as Map<String, dynamic>;
    final msg = await deskBindMessage(
      deviceId: v['device'] as String, sessionId: v['sessionId'] as String, commandId: v['commandId'] as String,
      phoneEd25519: hexBytes(v['phoneEd25519'] as String), pcEd25519: hexBytes(v['pcEd25519'] as String),
      perm: 'view', expiresAt: body['expiresAt'] as int, offer: v['offer'] as String, answer: v['answer'] as String,
    );
    expect(hexString(msg), v['bindMessage']);
  });

  test('a signed answer for this request is accepted', () async {
    expect(await check(v['body'] as Map<String, dynamic>), v['answer']);
  });

  test('anything else is refused', () async {
    final body = Map<String, dynamic>.from(v['body'] as Map);
    final otherOffer = (v['offer'] as String).replaceFirst('a=ice-ufrag:Ph0n', 'a=ice-ufrag:Ph1n');
    await expectLater(check(body, offer: otherOffer), throwsA(isA<DeskBadAnswer>()), reason: 'another offer than the one sent');
    await expectLater(check(body, session: '00000000-0000-4000-8000-000000000000'), throwsA(isA<DeskBadAnswer>()), reason: 'another session');
    await expectLater(check(body, pc: v['phoneEd25519'] as String), throwsA(isA<DeskBadAnswer>()), reason: 'another PC key');
    await expectLater(check(body, now: (body['expiresAt'] as int) + 1), throwsA(isA<DeskBadAnswer>()), reason: 'expired');
    await expectLater(check({...body, 'perm': 'control'}), throwsA(isA<DeskBadAnswer>()), reason: 'wider than asked');
    await expectLater(check({...body, 'proto': 2}), throwsA(isA<DeskBadAnswer>()), reason: 'protocol');
    // Another certificate in both bundled sections (one alone is an SDP error).
    final swapped = (v['answer'] as String).replaceAll('a=fingerprint:sha-256 11:', 'a=fingerprint:sha-256 22:');
    await expectLater(check({...body, 'answer': swapped}), throwsA(isA<DeskBadAnswer>().having((e) => e.reason, 'reason', 'signature')), reason: 'another PC certificate');
    await expectLater(check({...body, 'bindSig': 'AAAA'}), throwsA(isA<DeskBadAnswer>()));
  });

  test('a refusal is believed only with this session and a known reason', () async {
    final r = Map<String, dynamic>.from(v['refusal'] as Map);
    await expectLater(check(r), throwsA(isA<DeskRefused>().having((e) => e.reason, 'reason', 'busy')));
    await expectLater(check({...r, 'error': 'hacked'}), throwsA(isA<DeskBadAnswer>()));
    await expectLater(check({...r, 'proto': 0}), throwsA(isA<DeskBadAnswer>()));
    await expectLater(check(r, session: '00000000-0000-4000-8000-000000000000'), throwsA(isA<DeskBadAnswer>()));
  });

  test('UUIDs are canonical only', () {
    expect(canonicalUuidBytes('6f1c2a3b-4d5e-4f60-8a1b-2c3d4e5f6071'), isNotNull);
    expect(canonicalUuidBytes('6F1C2A3B-4D5E-4F60-8A1B-2C3D4E5F6071'), isNull);
    expect(canonicalUuidBytes('6f1c2a3b4d5e4f608a1b2c3d4e5f6071----'), isNull);
  });
}
