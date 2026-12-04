import '../relay_clock.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';
import '../models.dart';
import '../state.dart';
import 'e2ee.dart';
import 'key_store.dart';
import 'pinned_pcs.dart';
import 'signed.dart';

/// The user confirmed with biometrics or the device passcode, at most once
/// per [window] (docs/51 §3 "Stolen unlocked phone").
abstract class UserPresence {
  Future<bool> confirm(String reason);
}

class DeviceUserPresence implements UserPresence {
  DeviceUserPresence({LocalAuthentication? auth, this.window = const Duration(minutes: 5), DateTime Function()? clock})
      : _auth = auth ?? LocalAuthentication(),
        _clock = clock ?? DateTime.now;
  final LocalAuthentication _auth;
  final Duration window;
  final DateTime Function() _clock;
  DateTime? _last;

  @override
  Future<bool> confirm(String reason) async {
    final now = _clock();
    if (_last != null && now.difference(_last!) < window) return true;
    // A phone without a screen lock has nothing to check against.
    if (!await _auth.isDeviceSupported()) return true;
    final ok = await _auth.authenticate(localizedReason: reason, options: const AuthenticationOptions(stickyAuth: true));
    if (ok) _last = now;
    return ok;
  }
}

/// This phone's short id as a PC lists it in `trustedPhones`: the first 8
/// bytes of SHA-256 of its Ed25519 public key, as 16 hex characters.
Future<String> phoneShortId(PublicKeys phone) async => hexString((await sha256(phone.ed25519)).sublist(0, 8));

/// Whether [pc] still trusts this phone. Only a PC that requires signed
/// commands and lists its trusted phones can say no; older PCs (no list)
/// keep today's behaviour.
bool pcTrustsPhone(Device pc, String? shortId) => !pc.signed || pc.trustedPhones == null || shortId == null || pc.trustedPhones!.contains(shortId);

/// This phone's short id (its keys are created the first time it is needed).
final phoneShortIdProvider = FutureProvider<String>((ref) async => phoneShortId(await (await const E2eeKeyStore().loadOrCreate()).public()));

/// The PC removed this phone from its trusted phones: nothing was signed or sent.
class PcNoLongerTrusts implements Exception {
  const PcNoLongerTrusts();
}

/// The user did not confirm, so nothing was signed or sent.
class PresenceNotConfirmed implements Exception {
  const PresenceNotConfirmed();
}

/// Turns a command for a PC this phone paired with (mode required) into a
/// signed, sealed envelope. Returns null for other PCs, which keep the
/// plaintext requests.
class CommandSigner {
  CommandSigner({required this.pins, required this.keys, required this.presence, int Function()? now, this.distrusts})
      : _now = now ?? RelayClock.nowMs;
  /// True when the PC's own list says it no longer trusts this phone.
  final Future<bool> Function(String deviceId)? distrusts;
  final PinnedPcStore pins;
  final E2eeKeyStore keys;
  final UserPresence presence;
  final int Function() _now;

  Future<bool> signs(String deviceId) async => (await pins.all())[deviceId]?.mode == 'required';

  Future<Map<String, Object>?> envelope({required String deviceId, required String commandId, required String type, Map<String, Object?> fields = const {}, int? lifetimeMs}) async {
    final pin = (await pins.all())[deviceId];
    if (pin == null || pin.mode != 'required') return null;
    if (await distrusts?.call(deviceId) ?? false) throw const PcNoLongerTrusts();
    if (needsPresence(type, fields) && !await presence.confirm(_reason(type, fields))) throw const PresenceNotConfirmed();
    final phone = await keys.loadOrCreate();
    final now = _now();
    final sealed = await sealCommand(deviceId: deviceId, pcX25519: pin.keys.x25519, phone: phone, commandId: commandId, type: type, createdAt: now,
        expires: lifetimeMs == null ? null : now + lifetimeMs, fields: fields);
    return sealed.envelope;
  }

  static String _reason(String type, Map<String, Object?> fields) => switch (type) {
        'decide' => 'Confirm it\'s you to allow this on your PC',
        'away' => 'Confirm it\'s you to turn Away off',
        'desk.open' => 'Confirm it\'s you to see your PC\'s screen',
        _ => 'Confirm it\'s you to run this on your PC',
      };
}

final userPresenceProvider = Provider<UserPresence>((_) => DeviceUserPresence());
final commandSignerProvider = Provider<CommandSigner>((ref) => CommandSigner(
      pins: ref.watch(pinnedPcStoreProvider),
      keys: const E2eeKeyStore(),
      presence: ref.watch(userPresenceProvider),
      distrusts: (id) async {
        Device? pc;
        for (final d in ref.read(devicesProvider).valueOrNull ?? const <Device>[]) {
          if (d.id == id) pc = d;
        }
        if (pc == null || pc.trustedPhones == null) return false;
        return !pcTrustsPhone(pc, await ref.read(phoneShortIdProvider.future));
      },
    ));
