import 'dart:async';
import 'dart:convert';
import 'known_hosts_store.dart';

/// Temporary upload files this phone created on a host, kept until the
/// upload finishes. Only files listed here are ever offered for removal: a
/// file name or date alone never proves that a file is ours. (A user file
/// can match the naming, and another device's upload can be in progress.)
class PartialLedger {
  PartialLedger([this.kv = const OsSecureKv(), this.cap = 50, this.totalCap = 200]);
  final SecureKv kv;
  final int cap, totalCap;

  /// Temp files being written right now, by any screen (owner|path). These
  /// are never offered for removal, even by another screen on the same host.
  final running = <String>{};
  static String runKey(String owner, String path) => '$owner|$path';
  static const _key = 'pygg_ssh_partials_v1';
  Future<void> _queue = Future.value();

  Future<Map<String, List<String>>> _read() async {
    final raw = await kv.read(_key);
    if (raw == null) return {};
    try {
      final v = jsonDecode(raw);
      if (v is! Map) return {};
      return {
        for (final e in v.entries)
          if (e.key is String && e.value is List) e.key as String: [for (final p in e.value as List) if (p is String && p.length < 4096) p],
      };
    } on FormatException {
      // Losing this only means not offering a cleanup: never a deletion.
      return {};
    }
  }

  Future<void> _update(void Function(Map<String, List<String>> m) f) => _queue = _queue.then((_) async {
        final m = await _read();
        f(m);
        m.removeWhere((_, v) => v.isEmpty);
        await kv.write(_key, jsonEncode(m));
      }).catchError((Object _) {});

  /// Records [path] (a temp file about to be written) for host [owner].
  Future<void> add(String owner, String path) => _update((m) {
        final l = m.putIfAbsent(owner, () => []);
        l
          ..remove(path)
          ..add(path);
        if (l.length > cap) l.removeRange(0, l.length - cap);
        // Bound the whole record too (hosts deleted or no longer used).
        var total = m.values.fold<int>(0, (a, v) => a + v.length);
        for (final k in [...m.keys]) {
          if (total <= totalCap) break;
          if (k == owner) continue;
          total -= m[k]!.length;
          m.remove(k);
        }
      });

  Future<void> remove(String owner, String path) => _update((m) => m[owner]?.remove(path));

  Future<Set<String>> owned(String owner) async {
    await _queue;
    return {...(await _read())[owner] ?? const <String>[]};
  }
}
