import 'dart:io' show HttpDate;

/// The relay's clock, read from the Date header of its replies. A PC refuses
/// signed commands dated too far in its future, so a phone whose own clock
/// runs ahead (or behind) dates them by the relay's time instead. Small
/// differences (under 5 s, the header has 1 s resolution) are ignored.
class RelayClock {
  static int _offsetMs = 0;
  static int get offsetMs => _offsetMs;

  static void observe(Map<String, String> headers, {DateTime? now}) {
    final date = headers['date'];
    if (date == null) return;
    try {
      final off = HttpDate.parse(date).millisecondsSinceEpoch - (now ?? DateTime.now()).millisecondsSinceEpoch;
      // A clock off by more than a day is the relay's problem, not this phone's.
      _offsetMs = off.abs() < 5000 || off.abs() > 86400000 ? 0 : off;
    } catch (_) {}
  }

  static int nowMs() => DateTime.now().millisecondsSinceEpoch + _offsetMs;

  /// For comparing with times the PC set (expiry, sentAt, observedAt).
  static DateTime now() => DateTime.fromMillisecondsSinceEpoch(nowMs());

  /// Tests only.
  static void reset() => _offsetMs = 0;
}
