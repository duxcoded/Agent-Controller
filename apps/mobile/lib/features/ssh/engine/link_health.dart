import 'dart:async';
import 'dart:math';
import 'package:flutter/foundation.dart';

/// How the connection is doing, from the app's own pings (SSH keepalive
/// requests that the server must answer).
enum LinkQuality {
  /// No reply measured yet.
  unknown,
  good,
  /// Slow or uneven replies.
  fair,
  /// Very slow, or a recent stall.
  poor,
  /// A ping has been waiting longer than [HealthMonitor.stallAfter].
  stalled,
  /// No reply for [HealthMonitor.deadAfter]: the connection is treated as lost.
  lost,
}

@immutable
class LinkHealth {
  const LinkHealth({this.quality = LinkQuality.unknown, this.rttMs, this.jitterMs, this.waitingMs, this.stallsRecently = 0});
  final LinkQuality quality;
  /// Smoothed round trip (ms).
  final int? rttMs;
  /// Smoothed variation between replies (ms).
  final int? jitterMs;
  /// While a ping is unanswered: how long it has waited (ms).
  final int? waitingMs;
  /// Stalls in the last few minutes.
  final int stallsRecently;

  static LinkQuality grade({required int rttMs, required int jitterMs, required int stalls}) {
    if (stalls >= 2 || rttMs >= 800) return LinkQuality.poor;
    if (stalls == 1 || rttMs >= 250 || jitterMs >= 150) return LinkQuality.fair;
    return LinkQuality.good;
  }
}

/// Pings on its own timer so a dead link is noticed in seconds, not when TCP
/// gives up minutes later. dartssh2's keepalive is turned off: it never times
/// out and swallows errors.
class HealthMonitor {
  HealthMonitor({
    required this.ping,
    required this.onDead,
    this.interval = const Duration(seconds: 5),
    this.stallAfter = const Duration(seconds: 8),
    this.deadAfter = const Duration(seconds: 25),
  });

  final Future<void> Function() ping;
  /// Called once when no reply came for [deadAfter].
  final void Function() onDead;
  final Duration interval, stallAfter, deadAfter;

  final health = ValueNotifier(const LinkHealth());
  Timer? _tick;
  Stopwatch? _waiting;
  double? _rtt, _jitter;
  final _stalls = <DateTime>[];
  bool _dead = false, _stalledThisPing = false;

  void start() {
    _tick ??= Timer.periodic(const Duration(seconds: 1), (_) => _onTick());
    checkNow();
  }

  int _sinceLast = 0;
  void _onTick() {
    final w = _waiting;
    if (w != null) {
      final ms = w.elapsedMilliseconds;
      if (ms >= deadAfter.inMilliseconds) {
        _die();
        return;
      }
      if (ms >= stallAfter.inMilliseconds) {
        if (!_stalledThisPing) {
          _stalledThisPing = true;
          _stalls.add(DateTime.now());
        }
        _set(LinkHealth(quality: LinkQuality.stalled, rttMs: _rtt?.round(), jitterMs: _jitter?.round(), waitingMs: ms, stallsRecently: _recentStalls()));
      }
      return;
    }
    if (++_sinceLast * 1000 >= interval.inMilliseconds) checkNow();
  }

  /// Ping now (e.g. when the app comes back to the foreground). If a ping is
  /// already out, its clock restarts: while the app was frozen in the
  /// background nothing could be read, so that wait says nothing about the
  /// link and must not count toward [deadAfter].
  void checkNow() {
    if (_dead) return;
    final w = _waiting;
    if (w != null) {
      w
        ..reset()
        ..start();
      _stalledThisPing = false;
      return;
    }
    _sinceLast = 0;
    final sw = Stopwatch()..start();
    _waiting = sw;
    _stalledThisPing = false;
    ping().then((_) {
      if (_dead || !identical(_waiting, sw)) return;
      _waiting = null;
      _record(sw.elapsedMilliseconds);
    }, onError: (Object _) {
      if (_dead || !identical(_waiting, sw)) return;
      // A failed ping means the transport is going away; done/close reports it.
      _waiting = null;
    });
  }

  void _record(int ms) {
    final prev = _rtt;
    _rtt = prev == null ? ms.toDouble() : prev * 0.7 + ms * 0.3;
    final dev = prev == null ? 0.0 : (ms - prev).abs().toDouble();
    _jitter = _jitter == null ? dev : _jitter! * 0.7 + dev * 0.3;
    final stalls = _recentStalls();
    _set(LinkHealth(quality: LinkHealth.grade(rttMs: _rtt!.round(), jitterMs: _jitter!.round(), stalls: stalls), rttMs: _rtt!.round(), jitterMs: _jitter!.round(), stallsRecently: stalls));
  }

  int _recentStalls() {
    final cutoff = DateTime.now().subtract(const Duration(minutes: 3));
    _stalls.removeWhere((t) => t.isBefore(cutoff));
    return _stalls.length;
  }

  void _die() {
    if (_dead) return;
    _dead = true;
    _set(LinkHealth(quality: LinkQuality.lost, rttMs: _rtt?.round(), waitingMs: _waiting?.elapsedMilliseconds, stallsRecently: _recentStalls()));
    stop();
    onDead();
  }

  void _set(LinkHealth h) => health.value = h;

  void stop() {
    _tick?.cancel();
    _tick = null;
  }

  void dispose() {
    stop();
    health.dispose();
  }
}

/// Backoff for reconnecting a tmux tab: 1, 2, 4, 8, 15, 30, 30… s with ±20 %
/// jitter, for at most [maxAttempts]. Never used for host key or sign-in
/// failures (those need the user).
class ReconnectPolicy {
  const ReconnectPolicy({this.maxAttempts = 10, this.unit = const Duration(seconds: 1)});
  final int maxAttempts;
  /// One step of the schedule (1 s in the app; shorter in tests).
  final Duration unit;
  static const _steps = [1, 2, 4, 8, 15, 30];

  Duration? delay(int attempt, [Random? random]) {
    if (attempt >= maxAttempts) return null;
    final base = _steps[min(attempt, _steps.length - 1)] * unit.inMilliseconds;
    final j = ((random ?? Random()).nextDouble() * 0.4 - 0.2) * base;
    return Duration(milliseconds: (base + j).round());
  }
}
