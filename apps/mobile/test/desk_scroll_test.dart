import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/desk/desk_scroll.dart';

void main() {
  late List<(int, int)> sent;
  late DeskScroller s;
  setUp(() {
    sent = [];
    s = DeskScroller((dx, dy) => sent.add((dx, dy)));
  });
  int sumY() => sent.fold(0, (a, e) => a + e.$2);
  int sumX() => sent.fold(0, (a, e) => a + e.$1);

  test('content follows the finger: 1:1 at the shown scale', () {
    s.start(1280, 2560); // picture shown at half size: one unit = 12.5 phone px
    s.drag(const Offset(0, -125)); // finger up 125 px = 250 PC px = content up = scroll down
    expect(sumY(), -10);
    expect(sumX(), 0);
  });

  test('one axis per swipe', () {
    s.start(2560, 2560);
    s.drag(const Offset(5, -30));
    s.drag(const Offset(40, -30)); // sideways drift is ignored once vertical
    expect(sumX(), 0);
    expect(sumY(), -2);
    s.start(2560, 2560);
    s.drag(const Offset(-60, 10)); // finger left = content left = wheel right (positive dx after flip)
    expect(sent.last, (2, 0));
  });

  test('a flick keeps going, slows down and stops; a touch stops it', () {
    s.start(2560, 2560);
    s.drag(const Offset(0, -30));
    expect(s.release(const Offset(0, -3000)), isTrue);
    var ticks = 0;
    while (s.tick(1 / 60)) { ticks++; }
    expect(ticks, greaterThan(30));
    expect(sumY(), lessThan(-30), reason: 'about 1000 px of momentum at 25 px per unit');
    s.start(2560, 2560);
    expect(s.release(const Offset(0, -100)), isFalse, reason: 'a slow lift just stops');
    s.drag(const Offset(0, -30));
    s.release(const Offset(0, -3000));
    s.stop();
    expect(s.tick(1 / 60), isFalse);
  });

  test('large moves split into messages the PC accepts', () {
    s.start(100, 2560); // tiny picture: unit clamps to 4 px
    s.drag(const Offset(0, 1000));
    expect(sent.every((e) => e.$2.abs() <= 80), isTrue);
    expect(sumY(), 250);
  });

  test('a quick flick without a gesture velocity uses its own speed', () {
    var t = 0.0;
    final q = DeskScroller((dx, dy) => sent.add((dx, dy)), clock: () => t);
    q.start(2560, 2560);
    for (var i = 0; i < 6; i++) { t += 0.02; q.drag(const Offset(0, -60)); } // 3000 px/s
    expect(q.release(Offset.zero), isTrue);
    final held = DeskScroller((dx, dy) {}, clock: () => t);
    held.start(2560, 2560);
    for (var i = 0; i < 6; i++) { t += 0.02; held.drag(const Offset(0, -60)); }
    t += 0.2; // the finger rested before lifting
    expect(held.release(Offset.zero), isFalse);
  });
}
