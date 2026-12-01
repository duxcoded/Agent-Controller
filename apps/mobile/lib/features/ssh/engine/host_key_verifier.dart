import 'dart:convert';
import 'dart:typed_data';
import '../data/known_hosts_store.dart';
import '../domain/endpoint.dart';
import '../domain/known_host.dart';

/// Asks the user whether to trust a host key seen for the first time. The UI
/// shows endpoint, key type and fingerprint, and how to check it out of band.
/// Returning false (or throwing) cancels the connection.
typedef FirstKeyPrompt = Future<bool> Function(HostEndpoint endpoint, String keyType, String fingerprint);

/// Why the last host key check refused the connection, for the error screen.
enum HostKeyRefusal { changed, declined, damagedStore, malformed }

/// Decides on the key the server presents during key exchange, before any
/// password, key signature or keyboard-interactive answer is sent: dartssh2
/// calls this before NEWKEYS, and authentication only starts after it.
///
/// - pinned and equal → continue
/// - pinned and different → refuse, no prompt (no quick "accept anyway")
/// - not pinned → ask; pin only if the user trusts it
/// - store unreadable or anything unexpected → refuse
class HostKeyVerifier {
  HostKeyVerifier({required this.endpoint, required this.store, required this.prompt});
  final HostEndpoint endpoint;
  final KnownHostsStore store;
  final FirstKeyPrompt prompt;

  HostKeyRefusal? refusal;
  /// The key the server presented, when known (shown on the mismatch screen).
  String? seenType, seenFingerprint;

  /// Pass as dartssh2's `onVerifyHostKey`.
  Future<bool> call(String type, Uint8List fingerprint) async {
    refusal = null;
    try {
      final fp = utf8.decode(fingerprint);
      seenType = type;
      seenFingerprint = fp;
      if (!KnownHost.validFingerprint(fp)) {
        refusal = HostKeyRefusal.malformed;
        return false;
      }
      final pinned = await store.lookup(endpoint.canonical);
      switch (judgeHostKey(pinned, type, fp)) {
        case HostKeyStatus.trusted:
          return true;
        case HostKeyStatus.changed:
          refusal = HostKeyRefusal.changed;
          return false;
        case HostKeyStatus.unknown:
          final ok = await prompt(endpoint, type, fp);
          if (!ok) {
            refusal = HostKeyRefusal.declined;
            return false;
          }
          await store.trust(KnownHost(endpoint: endpoint.canonical, keyType: type, fingerprint: fp, trustedAt: DateTime.now()));
          return true;
      }
    } on KnownHostsDamaged {
      refusal = HostKeyRefusal.damagedStore;
      return false;
    } catch (_) {
      refusal ??= HostKeyRefusal.declined;
      return false;
    }
  }
}
