import 'dart:async';
import 'dart:convert';
import 'known_hosts_store.dart';

/// What happened to a host's connections, for the Logs › History tab.
/// Transitions only (never every ping), no secrets, no terminal content.
enum SshEventKind {
  connected,
  failed,
  stalled,
  recovered,
  lost,
  reconnecting,
  reconnected,
  gaveUp,
  disconnected,
  hostKeyTrusted,
}

class SshEvent {
  const SshEvent(this.at, this.kind, {this.detail = '', this.ms, this.tab = ''});
  final DateTime at;
  final SshEventKind kind;
  /// Short, fixed wording from the app (never server output).
  final String detail;
  /// RTT, wait or setup time, when it applies.
  final int? ms;
  /// Which terminal it happened in ("tmux web", "shell 2"), so events from
  /// several tabs on one host can be told apart. App wording only.
  final String tab;

  SshEvent withTab(String t) => SshEvent(at, kind, detail: detail, ms: ms, tab: t);

  Map<String, Object> toJson() => {'t': at.millisecondsSinceEpoch, 'k': kind.name, if (detail.isNotEmpty) 'd': detail, if (ms != null) 'ms': ms!, if (tab.isNotEmpty) 'tb': tab};

  static SshEvent? fromJson(Object? v) {
    if (v is! Map) return null;
    final t = v['t'], k = v['k'], d = v['d'] ?? '', ms = v['ms'], tb = v['tb'] ?? '';
    final kind = SshEventKind.values.where((e) => e.name == k).firstOrNull;
    if (t is! int || kind == null || d is! String || d.length > 200 || (ms != null && ms is! int) || tb is! String || tb.length > 64) return null;
    return SshEvent(DateTime.fromMillisecondsSinceEpoch(t), kind, detail: d, ms: ms as int?, tab: tb);
  }
}

/// Per-host history in the keystore (it names hosts and times, so it is
/// kept with the other SSH data, on this phone only). Newest first, capped.
class EventLog {
  EventLog([this.kv = const OsSecureKv(), this.cap = 200]);
  final SecureKv kv;
  final int cap;
  static String _key(String hostId) => 'pygg_ssh_events_v1_$hostId';
  Future<void> _queue = Future.value();

  Future<List<SshEvent>> read(String hostId) async {
    final raw = await kv.read(_key(hostId));
    if (raw == null) return [];
    try {
      final v = jsonDecode(raw);
      if (v is! List) return [];
      return [for (final e in v) if (SshEvent.fromJson(e) case final x?) x];
    } on FormatException {
      // History is not security-relevant: a damaged one starts over.
      return [];
    }
  }

  /// Adds one event. Writes are serialised so concurrent events don't lose
  /// each other.
  Future<void> add(String hostId, SshEvent e) => _queue = _queue.then((_) async {
        final list = await read(hostId);
        list.insert(0, e);
        if (list.length > cap) list.removeRange(cap, list.length);
        await kv.write(_key(hostId), jsonEncode([for (final x in list) x.toJson()]));
      }).catchError((Object _) {});

  Future<void> clear(String hostId) => _queue = _queue.then((_) => kv.delete(_key(hostId))).catchError((Object _) {});
}
