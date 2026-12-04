// Phone-style scrolling of the PC (touch mode, docs/remote-desktop/14): the content follows the
// finger, one axis per swipe, and a flick keeps going and slows down like on the phone.
//
// The PC gets wheel messages in quarter notches. Chrome scrolls about 25 px per quarter notch
// (measured on the PC: 8 x 30 units = 200 px), so one unit is worth about 25 PC pixels, which is
// 25 * (shown width / display width) on the phone's screen.
import 'dart:math' as math;
import 'dart:ui' show Offset;

class DeskScroller {
  DeskScroller(this.send, {double Function()? clock}) : _clock = clock ?? _stopwatchSeconds;

  /// Sends one wheel step: (dx, dy) in quarter notches, Windows signs (positive dy scrolls up).
  final void Function(int dx, int dy) send;

  /// Seconds, for the scroller's own speed estimate.
  final double Function() _clock;
  static final _watch = Stopwatch()..start();
  static double _stopwatchSeconds() => _watch.elapsedMicroseconds / 1e6;
  /// Recent finger positions along the chosen axis: (time, position).
  final _recent = <(double, double)>[];
  double _travel = 0;

  /// PC pixels one quarter notch scrolls in a browser.
  static const pcPixelsPerUnit = 25.0;

  /// Below this speed (phone px/s) a lifted finger just stops.
  static const minFlingSpeed = 250.0;

  /// Momentum fades by e every 1/[friction] s (a 3000 px/s flick travels about 1000 px).
  static const friction = 3.0;

  double _unit = 20;
  int _axis = 0; // 0 undecided, 1 vertical, 2 horizontal
  double _acc = 0;
  Offset _v = Offset.zero;

  bool get flinging => _v != Offset.zero;

  /// A new swipe: [shownWidth] is the picture's width on the phone, [displayWidth] the PC's.
  void start(double shownWidth, int displayWidth) {
    stop();
    final scale = displayWidth > 0 && shownWidth > 0 ? shownWidth / displayWidth : 1.0;
    _unit = (pcPixelsPerUnit * scale).clamp(4.0, 80.0);
    _axis = 0;
    _acc = 0;
    _recent.clear();
    _travel = 0;
  }

  /// The finger moved by [delta] phone pixels.
  void drag(Offset delta) {
    if (_axis == 0) {
      if (delta.distance < 1) return;
      _axis = delta.dy.abs() >= delta.dx.abs() ? 1 : 2;
    }
    final along = _axis == 1 ? delta.dy : delta.dx;
    if (!flinging) {
      _travel += along;
      final now = _clock();
      _recent.add((now, _travel));
      while (_recent.length > 2 && now - _recent.first.$1 > 0.1) { _recent.removeAt(0); }
    }
    _acc += along;
    final n = (_acc / _unit).truncate();
    if (n == 0) return;
    _acc -= n * _unit;
    // Finger down = content down = wheel up (positive); finger left = content left = wheel right.
    for (var left = n; left != 0;) {
      final step = left.clamp(-80, 80);
      left -= step;
      if (_axis == 1) { send(0, step); } else { send(-step, 0); }
    }
  }

  /// The finger left the screen at [velocity] phone px/s: returns whether momentum follows.
  /// When [velocity] is zero (a very quick swipe gives the gesture too few points), the speed over
  /// the last 100 ms of movement is used instead.
  bool release(Offset velocity) {
    var along = _axis == 1 ? Offset(0, velocity.dy) : _axis == 2 ? Offset(velocity.dx, 0) : Offset.zero;
    if (along == Offset.zero && _recent.length >= 2) {
      final (t0, p0) = _recent.first;
      final (t1, p1) = _recent.last;
      // A finger that stopped before lifting does not fling.
      if (t1 - t0 >= 0.016 && _clock() - t1 < 0.05) {
        final v = ((p1 - p0) / (t1 - t0)).clamp(-8000.0, 8000.0);
        along = _axis == 1 ? Offset(0, v) : Offset(v, 0);
      }
    }
    _v = along.distance >= minFlingSpeed ? along : Offset.zero;
    return flinging;
  }

  /// One momentum step of [dt] seconds; false once it has stopped.
  bool tick(double dt) {
    if (!flinging) return false;
    drag(_v * dt);
    _v = _v * math.exp(-friction * dt);
    if (_v.distance < 60) _v = Offset.zero;
    return flinging;
  }

  /// A finger touched the screen: momentum ends at once, like on the phone.
  void stop() => _v = Offset.zero;
}
