// Unlocking the locked PC from the phone (docs/remote-desktop/17, U2).
//
// The phone asks with message 9. The PC's unlock service answers through the helper with a challenge
// (134: nonce 32, session u32 BE, expiry i64 BE ms). After the user confirms it is them, the phone
// signs it with its own Ed25519 key and sends 8 + the signature. The PC answers 135 + a result:
// 0 granted, then the lock screen shows and the phone's keyboard types into it.
import 'dart:typed_data';

import '../../core/e2ee/e2ee.dart';

const deskUnlockLabel = 'pygg-sync desk-unlock v1';

/// Phone -> PC: "I want to unlock".
Uint8List deskWantUnlockMsg() => Uint8List.fromList([9]);

/// Phone -> PC: the signature over the challenge.
Uint8List deskUnlockSigMsg(List<int> sig) => Uint8List.fromList([8, ...sig]);

/// A challenge from the PC.
class DeskUnlockChallenge {
  DeskUnlockChallenge(this.nonce, this.session, this.expiresMs);
  final Uint8List nonce;
  final int session;
  final int expiresMs;

  /// From message 134's payload (44 bytes), or null.
  static DeskUnlockChallenge? parse(List<int> b) {
    if (b.length != 44) return null;
    final d = ByteData.sublistView(Uint8List.fromList(b));
    return DeskUnlockChallenge(Uint8List.fromList(b.sublist(0, 32)), d.getUint32(32, Endian.big), d.getInt64(36, Endian.big));
  }

  /// What the phone signs (the PC checks the same bytes).
  Uint8List message() {
    final s = ByteData(4)..setUint32(0, session, Endian.big);
    final e = ByteData(8)..setInt64(0, expiresMs, Endian.big);
    return frame(deskUnlockLabel, [nonce, s.buffer.asUint8List(), e.buffer.asUint8List()]);
  }
}

/// The native layer's unlock report: (sequence, message type, payload), or null when none yet.
(int, int, Uint8List)? parseDeskUnlock(Uint8List b) {
  if (b.length < 9) return null;
  final seq = ByteData.sublistView(b, 0, 8).getUint64(0, Endian.little);
  return (seq, b[8], Uint8List.sublistView(b, 9));
}

/// Why the PC said no (message 135).
String deskUnlockReason(int code) => switch (code) {
      1 => 'Unlocking from the phone is not set up on this PC. On the PC run: pygg-sync desk unlock on <this phone>',
      2 => 'This phone is not allowed to unlock this PC. On the PC run: pygg-sync desk unlock on <this phone>',
      3 => 'That took too long. Try again.',
      5 => 'The PC is not locked any more.',
      6 => 'Unlocking stopped (it lasts 5 minutes). Tap Unlock to start again.',
      _ => 'The PC could not start unlocking. Try again.',
    };
