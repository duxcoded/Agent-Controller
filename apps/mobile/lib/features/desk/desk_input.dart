// Remote control messages for the PC's helper (docs/remote-desktop/14, native/desk/src/input.rs).
// Little-endian, first byte = type. The PC validates everything and only injects input when the
// session was opened with control; display choice works in every session.
import 'dart:typed_data';

/// Channel 0: `ctl` (reliable, ordered). Channel 1: `move` (only the newest position matters).
const deskCtl = 0, deskMove = 1;

Uint8List _u16(int type, List<int> fields, {List<int> tail = const []}) {
  final b = BytesBuilder();
  b.addByte(type);
  for (final f in fields) {
    b.add([f & 0xff, (f >> 8) & 0xff]);
  }
  b.add(tail);
  return b.toBytes();
}

int _clamp16(double v) => v.isNaN ? 0 : v.round().clamp(0, 65535);

/// Pointer at (x, y) in 0..1 across the shown display. [seq] is the counter moves and clicks
/// share: the PC drops a move older than the last click (the channels have no common order).
Uint8List deskMoveMsg(double x, double y, int seq) => _u16(1, [_clamp16(x * 65535), _clamp16(y * 65535), seq & 0xffff]);

/// Button 0 left, 1 right, 2 middle; a click carries its own position and [seq].
Uint8List deskButtonMsg(int button, bool down, double x, double y, int seq) =>
    Uint8List.fromList([2, button, down ? 1 : 0, ..._u16(0, [_clamp16(x * 65535), _clamp16(y * 65535), seq & 0xffff]).sublist(1)]);

/// Wheel in quarter notches, for smooth phone-style scrolling (positive dy scrolls up, like Windows).
Uint8List deskWheelMsg(int dx, int dy) => _u16(3, [dx.clamp(-80, 80) & 0xffff, dy.clamp(-80, 80) & 0xffff]);

Uint8List deskKeyMsg(int vk, bool down) => Uint8List.fromList([4, vk & 0xff, (vk >> 8) & 0xff, down ? 1 : 0]);

/// Text typed on the phone (UTF-8, at most 256 bytes per message).
List<Uint8List> deskTextMsgs(String text) {
  final out = <Uint8List>[];
  final buf = BytesBuilder();
  for (final r in text.runes) {
    final ch = String.fromCharCode(r);
    final bytes = Uint8List.fromList(ch.codeUnits.isEmpty ? const [] : _utf8(ch));
    if (buf.length + bytes.length > 256) {
      out.add(Uint8List.fromList([5, ...buf.takeBytes()]));
    }
    buf.add(bytes);
  }
  if (buf.length > 0) out.add(Uint8List.fromList([5, ...buf.takeBytes()]));
  return out;
}

List<int> _utf8(String s) {
  final out = <int>[];
  for (final r in s.runes) {
    if (r < 0x80) {
      out.add(r);
    } else if (r < 0x800) {
      out.addAll([0xc0 | (r >> 6), 0x80 | (r & 0x3f)]);
    } else if (r < 0x10000) {
      out.addAll([0xe0 | (r >> 12), 0x80 | ((r >> 6) & 0x3f), 0x80 | (r & 0x3f)]);
    } else {
      out.addAll([0xf0 | (r >> 18), 0x80 | ((r >> 12) & 0x3f), 0x80 | ((r >> 6) & 0x3f), 0x80 | (r & 0x3f)]);
    }
  }
  return out;
}

final deskReleaseMsg = Uint8List.fromList([6]);
Uint8List deskDisplayMsg(int index) => Uint8List.fromList([7, index & 0xff]);

/// Windows virtual-key codes the key bar uses (the PC accepts only an allowed list).
abstract final class Vk {
  static const back = 0x08, tab = 0x09, enter = 0x0D, shift = 0x10, ctrl = 0x11, alt = 0x12, esc = 0x1B;
  static const pageUp = 0x21, pageDown = 0x22, end = 0x23, home = 0x24, left = 0x25, up = 0x26, right = 0x27, down = 0x28;
  static const delete = 0x2E, win = 0x5B, f1 = 0x70;
  /// A letter or digit typed while a modifier is held goes as a key (Ctrl+C), not as text.
  static int? ofChar(String c) {
    if (c.length != 1) return null;
    final u = c.toUpperCase().codeUnitAt(0);
    if ((u >= 0x41 && u <= 0x5A) || (u >= 0x30 && u <= 0x39)) return u;
    return null;
  }
}

/// One display the PC offers (message 130).
class DeskDisplay {
  const DeskDisplay(this.index, this.width, this.height, this.primary);
  final int index, width, height;
  final bool primary;
}
