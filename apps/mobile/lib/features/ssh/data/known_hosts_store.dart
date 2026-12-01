import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../domain/known_host.dart';

/// Minimal key/value seam over the OS keystore so the store can be tested.
abstract interface class SecureKv {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

class OsSecureKv implements SecureKv {
  const OsSecureKv([this.storage = const FlutterSecureStorage()]);
  final FlutterSecureStorage storage;
  static const _ios = IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device);
  @override
  Future<String?> read(String key) => storage.read(key: key, iOptions: _ios);
  @override
  Future<void> write(String key, String value) => storage.write(key: key, value: value, iOptions: _ios);
  @override
  Future<void> delete(String key) => storage.delete(key: key, iOptions: _ios);
}

/// The known_hosts list could not be read. Connecting must stop: treating a
/// damaged list as empty would turn a key mismatch into a first-time prompt.
class KnownHostsDamaged implements Exception {
  const KnownHostsDamaged();
  @override
  String toString() => 'Saved host keys could not be read.';
}

/// Pinned SSH host keys, one per endpoint, in the OS keystore. Separate from
/// the Pygg E2EE pins: a different trust domain.
class KnownHostsStore {
  const KnownHostsStore([this.kv = const OsSecureKv()]);
  final SecureKv kv;
  static const key = 'pygg_ssh_known_hosts_v1';

  /// Throws [KnownHostsDamaged] if the stored list is unreadable or any entry
  /// is malformed (fail closed).
  Future<Map<String, KnownHost>> all() async {
    final raw = await kv.read(key);
    if (raw == null) return {};
    final Object? m;
    try {
      m = jsonDecode(raw);
    } on FormatException {
      throw const KnownHostsDamaged();
    }
    if (m is! Map) throw const KnownHostsDamaged();
    final out = <String, KnownHost>{};
    for (final e in m.entries) {
      final k = e.key;
      final h = k is String ? KnownHost.fromJson(k, e.value) : null;
      if (h == null) throw const KnownHostsDamaged();
      out[k as String] = h;
    }
    return out;
  }

  Future<KnownHost?> lookup(String endpoint) async => (await all())[endpoint];

  /// Pins the first key for an endpoint. Refuses to overwrite a different
  /// pinned key; use [forget] first (the explicit Replace flow).
  Future<void> trust(KnownHost host) async {
    final m = await all();
    final old = m[host.endpoint];
    if (old != null && (old.keyType != host.keyType || old.fingerprint != host.fingerprint)) {
      throw StateError('A different key is already pinned for ${host.endpoint}.');
    }
    m[host.endpoint] = host;
    await _save(m);
  }

  Future<void> forget(String endpoint) async {
    final m = await all()..remove(endpoint);
    await _save(m);
  }

  Future<void> _save(Map<String, KnownHost> m) =>
      kv.write(key, jsonEncode({for (final h in m.values) h.endpoint: h.toJson()}));
}
