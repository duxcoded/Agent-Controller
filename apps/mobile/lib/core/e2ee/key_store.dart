import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'e2ee.dart';

/// This phone's E2EE keys in the OS keystore: 64 bytes (X25519 secret |
/// Ed25519 seed), the same layout as `Keys::to_bytes` in Rust. On iOS the
/// item is `first_unlock_this_device`, so it never moves to another phone
/// through a backup; Android already has `allowBackup="false"`.
class E2eeKeyStore {
  const E2eeKeyStore({this.storage = const FlutterSecureStorage()});
  final FlutterSecureStorage storage;
  static const _key = 'pygg_e2ee_keys_v1';
  static const _ios = IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device);

  Future<E2eeKeys?> load() async {
    final raw = await storage.read(key: _key, iOptions: _ios);
    if (raw == null) return null;
    try {
      return E2eeKeys.fromBytes(base64.decode(raw));
    } on FormatException {
      return null;
    } on E2eeError {
      return null;
    }
  }

  /// The stored keys, or new ones saved first. Never replaces readable keys:
  /// a new key would silently break every PC that pinned the old one.
  Future<E2eeKeys> loadOrCreate() async {
    final existing = await load();
    if (existing != null) return existing;
    final keys = await E2eeKeys.generate();
    await storage.write(key: _key, value: base64.encode(keys.toBytes()), iOptions: _ios);
    return keys;
  }

  Future<void> delete() => storage.delete(key: _key, iOptions: _ios);
}
