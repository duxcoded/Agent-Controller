import 'dart:async';
import 'dart:convert';
import '../engine/tmux.dart';
import 'known_hosts_store.dart';

class RecentTmux {
  const RecentTmux(this.hostId, this.name, this.at, {this.created});
  final String hostId;
  final String name;
  final DateTime at;
  /// The session's creation time, when known: Resume attaches only to that
  /// very session, never to a new one that reuses the name.
  final DateTime? created;
}

/// tmux sessions this phone attached to recently, so they can be resumed in
/// one tap after Android ends the app (tabs live in memory and are gone
/// then). Session names only; nothing from inside the terminal.
class RecentTmuxStore {
  RecentTmuxStore([this.kv = const OsSecureKv(), this.cap = 6]);
  final SecureKv kv;
  final int cap;
  static const _key = 'pygg_ssh_tmux_recent_v1';
  Future<void> _queue = Future.value();

  Future<List<RecentTmux>> all() async {
    await _queue;
    return _readNow();
  }

  Future<void> _write(List<RecentTmux> l) => kv.write(_key, jsonEncode([
        for (final r in l) {'h': r.hostId, 'n': r.name, 't': r.at.millisecondsSinceEpoch, if (r.created != null) 'c': r.created!.millisecondsSinceEpoch ~/ 1000},
      ]));

  /// Newest first; one entry per host and session.
  Future<void> touch(String hostId, String name, {DateTime? created}) => _queue = _queue.then((_) async {
        final l = (await _readNow()).where((r) => !(r.hostId == hostId && r.name == name)).toList()..insert(0, RecentTmux(hostId, name, DateTime.now(), created: created));
        if (l.length > cap) l.removeRange(cap, l.length);
        await _write(l);
      }).catchError((Object _) {});

  /// The session ended, or the user asked to forget it.
  Future<void> forget(String hostId, String name) => _queue = _queue.then((_) async {
        await _write((await _readNow()).where((r) => !(r.hostId == hostId && r.name == name)).toList());
      }).catchError((Object _) {});

  Future<List<RecentTmux>> _readNow() async {
    final raw = await kv.read(_key);
    if (raw == null) return [];
    try {
      final v = jsonDecode(raw);
      if (v is! List) return [];
      return [
        for (final e in v)
          // Only names that are safe to put into a command (as when attaching).
          if (e is Map && e['h'] is String && e['n'] is String && e['t'] is int && TmuxName.valid(e['n'] as String) && (e['c'] == null || e['c'] is int))
            RecentTmux(e['h'] as String, e['n'] as String, DateTime.fromMillisecondsSinceEpoch(e['t'] as int), created: e['c'] is int ? DateTime.fromMillisecondsSinceEpoch((e['c'] as int) * 1000) : null),
      ];
    } on FormatException {
      return [];
    }
  }
}
