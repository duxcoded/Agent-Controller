import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/desk/desk_view.dart';

void main() {
  // A 2560x1080 display fitted into a 2280x1080 landscape phone: 2280x962, letterboxed top and bottom.
  const box = Size(2280, 1080);
  final base = Rect.fromLTWH(0, (1080 - 962) / 2, 2280, 962);

  test('unzoomed: touches map onto the picture, letterbox is outside', () {
    final v = DeskView();
    expect(v.toDisplay(const Offset(1140, 540), base), const Offset(0.5, 0.5));
    expect(v.toDisplay(const Offset(1140, 20), base), isNull, reason: 'black band above the picture');
    expect(v.toDisplay(Offset(0, base.top), base), Offset.zero);
  });

  test('pinch keeps the point under the fingers and maps exactly', () {
    final v = DeskView();
    const focal = Offset(600, 400);
    final before = v.toDisplay(focal, base)!;
    v.zoomAt(2.5, focal, base, box);
    expect(v.zoom, 2.5);
    final after = v.toDisplay(focal, base)!;
    expect((after - before).distance, lessThan(1e-9));
    // Round trip display -> screen -> display.
    final s = v.toScreen(0.3, 0.7, base);
    final back = v.toDisplay(s, base);
    if (back != null) expect((back - const Offset(0.3, 0.7)).distance, lessThan(1e-9));
  });

  test('zoomed picture always covers the screen; zoom is bounded', () {
    final v = DeskView();
    v.zoomAt(3, const Offset(10, 10), base, box);
    v.panBy(const Offset(5000, 5000), base, box);
    final s = v.shown(base);
    expect(s.left, lessThanOrEqualTo(0));
    expect(s.top, lessThanOrEqualTo(0));
    v.panBy(const Offset(-99999, -99999), base, box);
    final t = v.shown(base);
    expect(t.right, greaterThanOrEqualTo(box.width - 1e-6));
    expect(t.bottom, greaterThanOrEqualTo(box.height - 1e-6));
    v.zoomAt(99, const Offset(10, 10), base, box);
    expect(v.zoom, DeskView.maxZoom);
    v.zoomAt(0.2, const Offset(10, 10), base, box);
    expect(v.zoom, 1);
    expect(v.pan, Offset.zero);
  });

  test('the pointer is kept on screen while zoomed', () {
    final v = DeskView();
    v.zoomAt(4, const Offset(0, 0), base, box);
    v.keepVisible(0.95, 0.95, base, box);
    final p = v.toScreen(0.95, 0.95, base);
    expect(p.dx, lessThanOrEqualTo(box.width - 48 + 1e-6));
    expect(p.dy, lessThanOrEqualTo(box.height - 48 + 1e-6));
  });

  test('keyboard lift keeps the tapped text box above the keyboard and toolbar', () {
    // 1080 px tall, keyboard 500, toolbar 64: visible down to 516.
    expect(DeskView.keyboardLift(pointerY: 300, boxHeight: 1080, inset: 500, bar: 64), 0, reason: 'already visible');
    expect(DeskView.keyboardLift(pointerY: 800, boxHeight: 1080, inset: 500, bar: 64), 800 + 48 - 516);
    expect(DeskView.keyboardLift(pointerY: 1075, boxHeight: 1080, inset: 500, bar: 64), 564, reason: 'at most keyboard + toolbar');
    expect(DeskView.keyboardLift(pointerY: 300, boxHeight: 1080, inset: 500, bar: 64, current: 200), 200, reason: 'no jump back while typing');
    expect(DeskView.keyboardLift(pointerY: 800, boxHeight: 1080, inset: 0, current: 200), 0, reason: 'keyboard gone');
  });
}
