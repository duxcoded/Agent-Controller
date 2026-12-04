import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/desk/desk_input.dart';

/// Byte layouts the PC's helper parses (native/desk/src/input.rs, strict_parsing).
void main() {
  test('move and button carry position and the shared sequence number', () {
    expect(deskMoveMsg(0, 1, 7), [1, 0, 0, 255, 255, 7, 0]);
    expect(deskButtonMsg(0, true, 0, 0, 0x0102), [2, 0, 1, 0, 0, 0, 0, 2, 1]);
    expect(deskMoveMsg(0.5, 0.5, 65537).length, 7);
    expect(deskMoveMsg(0.5, 0.5, 65537).sublist(5), [1, 0], reason: 'the counter wraps at 16 bits');
  });
  test('wheel, keys, release, display', () {
    expect(deskWheelMsg(1, -1), [3, 1, 0, 255, 255]);
    expect(deskWheelMsg(0, 99), [3, 0, 0, 80, 0], reason: 'bounded like the PC (quarter notches)');
    expect(deskKeyMsg(Vk.win, false), [4, 0x5B, 0, 0]);
    expect(deskReleaseMsg, [6]);
    expect(deskDisplayMsg(1), [7, 1]);
  });
  test('text keeps whole characters, at most 256 bytes a message', () {
    final m = deskTextMsgs('a😀ệ');
    expect(m.length, 1);
    expect(utf8.decode(m.first.sublist(1)), 'a😀ệ');
    final long = deskTextMsgs('😀' * 100);
    expect(long.every((x) => x.length <= 257), isTrue);
    expect(long.map((x) => utf8.decode(x.sublist(1))).join(), '😀' * 100, reason: 'no character split between messages');
  });
}
