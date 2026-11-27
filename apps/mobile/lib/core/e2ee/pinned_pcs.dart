import 'dart:convert';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'e2ee.dart';

/// A PC whose keys this phone took from its QR, face to face.
class PinnedPc {
  const PinnedPc({required this.deviceId, required this.keys, required this.pinnedAt, this.mode = 'required', this.relay});
  final String deviceId;
  /// The relay origin this phone was connected to when it paired (null for
  /// pins made before it was recorded).
  final String? relay;
  /// `required`: once paired, this phone expects signed, verifiable data from
  /// the PC and never falls back to unsigned (docs/51 §5).
  final String mode;
  final PublicKeys keys;
  final DateTime pinnedAt;

  Map<String, Object> toJson() => {'x25519': hexString(keys.x25519), 'ed25519': hexString(keys.ed25519), 'pinnedAt': pinnedAt.millisecondsSinceEpoch, 'mode': mode, if (relay != null) 'relay': relay!};
  static PinnedPc? fromJson(String deviceId, Object? v) {
    if (v is! Map || v['x25519'] is! String || v['ed25519'] is! String || v['pinnedAt'] is! int) return null;
    final x = v['x25519'] as String, e = v['ed25519'] as String;
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(x) || !RegExp(r'^[0-9a-f]{64}$').hasMatch(e)) return null;
    return PinnedPc(deviceId: deviceId, keys: PublicKeys(hexBytes(x), hexBytes(e)), pinnedAt: DateTime.fromMillisecondsSinceEpoch(v['pinnedAt'] as int), mode: v['mode'] is String ? v['mode'] as String : 'required', relay: v['relay'] is String ? v['relay'] as String : null);
  }
}

/// What happens when a QR's keys meet what this phone already pinned.
enum PinCheck { fresh, same, changed }

/// The PCs this phone pinned, in the OS keystore (same protection as the
/// phone's own keys). A different key for a pinned PC is never accepted
/// silently: the user must scan again and confirm the change.
class PinnedPcStore {
  const PinnedPcStore({this.storage = const FlutterSecureStorage()});
  final FlutterSecureStorage storage;
  static const _key = 'pygg_e2ee_pcs_v1';
  static const _ios = IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device);

  Future<Map<String, PinnedPc>> all() async {
    final raw = await storage.read(key: _key, iOptions: _ios);
    if (raw == null) return {};
    try {
      final m = jsonDecode(raw);
      if (m is! Map) return {};
      return {for (final e in m.entries) if (PinnedPc.fromJson(e.key as String, e.value) case final p?) e.key as String: p};
    } on FormatException {
      return {};
    }
  }

  Future<PinCheck> check(String deviceId, PublicKeys keys) async {
    final p = (await all())[deviceId];
    return p == null ? PinCheck.fresh : p.keys == keys ? PinCheck.same : PinCheck.changed;
  }

  Future<void> pin(String deviceId, PublicKeys keys, {DateTime? now, String? relay}) async {
    final m = await all();
    m[deviceId] = PinnedPc(deviceId: deviceId, keys: keys, pinnedAt: now ?? DateTime.now(), relay: relay);
    await _save(m);
  }

  Future<void> forget(String deviceId) async {
    final m = await all()..remove(deviceId);
    await _save(m);
  }

  /// After this phone was signed out of [relay]: drop the PCs paired through
  /// it (and older pins that did not record a relay, which came from the
  /// only relay this phone used). Pins for other relays stay.
  Future<void> forgetRelay(String relay) async {
    final m = await all()..removeWhere((_, p) => p.relay == null || p.relay == relay);
    await _save(m);
  }

  Future<void> _save(Map<String, PinnedPc> m) =>
      storage.write(key: _key, value: jsonEncode({for (final p in m.values) p.deviceId: p.toJson()}), iOptions: _ios);
}

final pinnedPcStoreProvider = Provider<PinnedPcStore>((_) => const PinnedPcStore());
final pinnedPcsProvider = FutureProvider<Map<String, PinnedPc>>((ref) => ref.watch(pinnedPcStoreProvider).all());
