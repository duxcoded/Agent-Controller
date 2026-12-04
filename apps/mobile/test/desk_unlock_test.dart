import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/desk/desk_unlock.dart';

String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  test('the challenge signs the same bytes as the PC checks (native/desk/secure unlock_message)', () {
    final payload = <int>[...List.filled(32, 7), 0, 0, 0, 3, ...(ByteData(8)..setInt64(0, 1800000000000, Endian.big)).buffer.asUint8List()];
    final c = DeskUnlockChallenge.parse(payload)!;
    expect(c.session, 3);
    expect(c.expiresMs, 1800000000000);
    expect(hex(c.message()),
        '00000018707967672d73796e63206465736b2d756e6c6f636b207631000000200707070707070707070707070707070707070707070707070707070707070707000000040000000300000008000001a3185c5000');
    expect(DeskUnlockChallenge.parse(payload.sublist(1)), isNull);
  });

  test('native report and messages', () {
    expect(parseDeskUnlock(Uint8List(0)), isNull);
    final r = parseDeskUnlock(Uint8List.fromList([2, 0, 0, 0, 0, 0, 0, 0, 135, 0]))!;
    expect(r.$1, 2);
    expect(r.$2, 135);
    expect(r.$3, [0]);
    expect(deskWantUnlockMsg(), [9]);
    expect(deskUnlockSigMsg(List.filled(64, 1)).length, 65);
    expect(deskUnlockReason(2), contains('not allowed'));
  });
}
