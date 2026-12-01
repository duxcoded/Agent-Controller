// Probes of xterm.dart behaviour seen on the phone (S0). Documents what the
// emulator does today; a failing expectation here means upstream changed.
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

List<String> rows(Terminal t, int n) => [for (var i = 0; i < n; i++) t.buffer.lines[i].toString().trimRight()];

void main() {
  test('IL (CSI L) inserts a blank line and pushes lines down', () {
    final t = Terminal()..resize(20, 5);
    t.write('a\r\nb\r\nc');
    t.write('\x1b[1;1H\x1b[L');
    expect(rows(t, 4), ['', 'a', 'b', 'c']);
  });

  test('IL inside a scroll region (vim style)', () {
    final t = Terminal()..resize(20, 6);
    t.write('\x1b[?1049h'); // alt screen
    t.write('a\r\nb\r\nc\r\nd');
    t.write('\x1b[1;5r'); // region rows 1-5
    t.write('\x1b[1;1H\x1b[L');
    expect(rows(t, 5), ['', 'a', 'b', 'c', 'd']);
  });

  test('clear (CSI H, CSI 2J, CSI 3J) leaves no old text behind', () {
    final t = Terminal()..resize(20, 6);
    for (var i = 0; i < 10; i++) {
      t.write('old line number $i\r\n');
    }
    t.write('\x1b[H\x1b[2J\x1b[3J');
    t.write('ab\r\ncd\r\nef');
    final all = [for (var i = 0; i < t.buffer.lines.length; i++) t.buffer.lines[i].toString().trimRight()];
    expect(all.where((l) => l.contains('old')), isEmpty, reason: all.join('|'));
  });

  test('clear without 3J, then writing short lines', () {
    final t = Terminal()..resize(20, 6);
    for (var i = 0; i < 10; i++) {
      t.write('old line number $i\r\n');
    }
    t.write('\x1b[H\x1b[2J');
    t.write('ab\r\ncd\r\nef');
    final view = rows(t, t.buffer.lines.length).skip(t.buffer.lines.length - 6).toList();
    expect(view.where((l) => l.contains('old')), isEmpty, reason: view.join('|'));
  });

  test('clear, then the keyboard hides/shows (rows change): no old text returns', () {
    final t = Terminal()..resize(51, 40);
    for (var i = 0; i < 12; i++) {
      t.write('motd line number $i and general\r\n');
    }
    t.write('\x1b[H\x1b[2J\x1b[3J');
    t.resize(51, 22);
    t.write(r'$ echo Nhấn vào một đoạn để dán vào hộp văn bản.' '\r\n');
    t.resize(51, 40);
    t.resize(51, 22);
    t.write('xyz\r\n');
    final all = [for (var i = 0; i < t.buffer.lines.length; i++) t.buffer.lines[i].toString().trimRight()];
    expect(all.where((l) => l.contains('motd') || l.contains('general')), isEmpty, reason: all.join('|'));
  });

  test('80x24 output, shrink to 51 cols (reflow), clear, keyboard resizes', () {
    final t = Terminal(); // 80x24 until the view lays out
    t.write('Welcome to Alpine!\r\n\r\n');
    t.write('The Alpine Wiki contains a large amount of how-to guides and general\r\n');
    t.write('information about administrating Alpine systems.\r\nSee <https://wiki.alpinelinux.org/>.\r\n\r\n');
    t.write('You can setup the system with the command: setup-alpine\r\n\r\n');
    t.write('You may change this message by editing /etc/motd.\r\n\r\n\$ ');
    t.resize(51, 22);
    t.write('\x1b[H\x1b[2J\x1b[3J\$ ');
    t.resize(51, 40);
    t.resize(51, 22);
    t.write('echo x\r\nx\r\n\$ Nhấn vào một đoạn để dán vào hộp văn bản.\r\n\$ ');
    final all = [for (var i = 0; i < t.buffer.lines.length; i++) t.buffer.lines[i].toString().trimRight()];
    expect(all.where((l) => l.contains('general') || l.contains('pine')), isEmpty, reason: all.where((l) => l.isNotEmpty).join(' | '));
  });

  const motd = 'Welcome to Alpine!\r\n\r\nThe Alpine Wiki contains a large amount of how-to guides and general\r\n'
      'information about administrating Alpine systems.\r\nSee <https://wiki.alpinelinux.org/>.\r\n\r\n'
      'You can setup the system with the command: setup-alpine\r\n\r\nYou may change this message by editing /etc/motd.\r\n\r\n\$ ';
  for (final start in [22, 40]) {
    for (final afterClear in [
      <int>[],
      [40],
      [22],
      [40, 22],
      [22, 40],
      [40, 22, 40],
    ]) {
      test('motd at 51x$start, clear, resize $afterClear, type', () {
        final t = Terminal()..resize(51, start);
        t.write(motd);
        t.write('\x1b[H\x1b[2J\x1b[3J\$ ');
        for (final r in afterClear) {
          t.resize(51, r);
        }
        t.write('echo x\r\nx\r\n\$ Nhấn vào một đoạn để dán vào hộp văn bản.\r\n\$ ');
        for (final r in afterClear.reversed) {
          t.resize(51, r);
        }
        final all = [for (var i = 0; i < t.buffer.lines.length; i++) t.buffer.lines[i].toString().trimRight()];
        expect(all.where((l) => l.contains('general') || l.contains('pine')), isEmpty, reason: all.where((l) => l.isNotEmpty).join(' | '));
      });
    }
  }

  test('reverse index at top of region scrolls down (vim O on line 1)', () {
    final t = Terminal()..resize(20, 6);
    t.write('\x1b[?1049h');
    t.write('a\r\nb\r\nc\r\nd');
    t.write('\x1b[1;5r\x1b[1;1H\x1bM');
    expect(rows(t, 5), ['', 'a', 'b', 'c', 'd']);
  });
}
