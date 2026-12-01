import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import '../../../core/e2ee/e2ee.dart' as e2ee;
import '../../../core/models.dart';

/// A saved SSH host linked to a paired PC (docs/ssh/02-adr-host-pc-binding.md).
/// Metadata on this phone only; grants nothing.
class HostLink {
  const HostLink({required this.deviceId, required this.relay, required this.verified, this.ed25519, this.hostKey, required this.linkedAt});
  final String deviceId;
  /// Relay origin (scheme://host[:port]) the PC was on when linked.
  final String relay;
  /// True only after a valid `ssh-proof`.
  final bool verified;
  /// With [verified]: the PC key that signed, as pinned then (hex).
  final String? ed25519;
  /// With [verified]: the SSH host key fingerprint the proof was bound to.
  final String? hostKey;
  final DateTime linkedAt;

  Map<String, Object> toJson() => {
        'device': deviceId,
        'relay': relay,
        'verified': verified,
        if (ed25519 != null) 'ed25519': ed25519!,
        if (hostKey != null) 'hostKey': hostKey!,
        'at': linkedAt.millisecondsSinceEpoch,
      };

  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
  static final _hex32 = RegExp(r'^[0-9a-f]{64}$');
  static final _fp = RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$');

  static HostLink? fromJson(Object? v) {
    if (v is! Map) return null;
    final d = v['device'], r = v['relay'], ver = v['verified'], at = v['at'], k = v['ed25519'], h = v['hostKey'];
    if (d is! String || !_uuid.hasMatch(d) || r is! String || r.isEmpty || ver is! bool || at is! int) return null;
    if (ver && (k is! String || !_hex32.hasMatch(k) || h is! String || !_fp.hasMatch(h))) return null;
    return HostLink(deviceId: d, relay: r, verified: ver, ed25519: ver ? k as String : null, hostKey: ver ? h as String : null, linkedAt: DateTime.fromMillisecondsSinceEpoch(at));
  }
}

/// `https://relay.example.com/path` → `https://relay.example.com`.
String relayOrigin(String url) {
  final u = Uri.tryParse(url.trim());
  if (u == null || !u.hasScheme || u.host.isEmpty) return url.trim();
  return u.origin;
}

enum LinkStatus {
  /// Not linked.
  none,
  /// The PC is not on this phone's relay now (revoked, other relay or tenant).
  unavailable,
  /// Was verified, but the PC's pinned key or the host's SSH key changed.
  stale,
  /// Linked by the user, not proven.
  manual,
  /// Proven with the PC's pinned key over this host's SSH session.
  verified,
}

/// What a link means right now. Pure, so every case is tested.
LinkStatus linkStatus({
  required HostLink? link,
  required String? currentRelay,
  required List<Device> devices,
  required String? pinnedEd25519,
  required String? knownHostKey,
}) {
  if (link == null) return LinkStatus.none;
  if (currentRelay == null || relayOrigin(currentRelay) != link.relay) return LinkStatus.unavailable;
  if (!devices.any((d) => d.id == link.deviceId)) return LinkStatus.unavailable;
  if (!link.verified) return LinkStatus.manual;
  if (pinnedEd25519 == null || pinnedEd25519 != link.ed25519) return LinkStatus.stale;
  if (knownHostKey == null || knownHostKey != link.hostKey) return LinkStatus.stale;
  return LinkStatus.verified;
}

// ---------------------------------------------------------------- the proof

const proofLabel = 'pygg-sync ssh-host-proof v1';

String newProofNonce() {
  final r = Random.secure();
  return e2ee.hexString(List.generate(32, (_) => r.nextInt(256)));
}

/// The one command sent to the host. Both arguments are checked first, so
/// nothing else can reach the remote shell.
String proofCommand(String nonceHex, String hostKey) {
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(nonceHex)) throw ArgumentError('nonce');
  if (!HostLink._fp.hasMatch(hostKey)) throw ArgumentError('hostKey');
  return 'pygg-sync ssh-proof $nonceHex $hostKey --json';
}

Uint8List proofMessage(String deviceId, List<int> nonce, String hostKey, String origin) {
  final d = e2ee.hexBytes(deviceId.replaceAll('-', ''));
  return e2ee.frame(proofLabel, [d, nonce, utf8.encode(hostKey), utf8.encode(origin)]);
}

enum ProofFailure { notInstalled, notSetUp, notConnected, notPaired, vaultLocked, wrongDevice, wrongRelay, badSignature, notPinned, garbled }

class ProofError implements Exception {
  const ProofError(this.kind, [this.detail]);
  final ProofFailure kind;
  final String? detail;
  @override
  String toString() => 'ProofError(${kind.name})';
}

/// Checks the CLI's answer. Returns the link to save, or throws [ProofError].
Future<HostLink> checkProof({
  required int? exitCode,
  required String stdout,
  required String stderr,
  required String expectDevice,
  required String currentRelay,
  required String nonceHex,
  required String hostKey,
  required String? pinnedEd25519,
  DateTime? now,
}) async {
  final out = stdout.trim();
  Map<String, Object?>? j;
  try {
    final v = jsonDecode(out.isEmpty ? '{}' : out);
    if (v is Map<String, Object?>) j = v;
  } on FormatException {
    j = null;
  }
  if (j == null || j['ok'] != true) {
    final err = (j?['error'] as String?) ?? '';
    final all = '$err $stderr'.toLowerCase();
    if (exitCode == 127 || all.contains('not found') || all.contains('not recognized') || all.contains('no such file')) {
      if (!err.startsWith('not_')) throw const ProofError(ProofFailure.notInstalled);
    }
    if (err.startsWith('not_set_up')) throw const ProofError(ProofFailure.notSetUp);
    if (err.startsWith('not_connected')) throw const ProofError(ProofFailure.notConnected);
    if (err.startsWith('not_paired')) throw const ProofError(ProofFailure.notPaired);
    if (err.startsWith('vault_unavailable')) throw const ProofError(ProofFailure.vaultLocked);
    if (j == null && exitCode != 0) throw const ProofError(ProofFailure.notInstalled);
    throw ProofError(ProofFailure.garbled, err.isEmpty ? null : err);
  }
  final device = j['device'], origin = j['origin'], sig = j['signature'];
  if (device is! String || origin is! String || sig is! String) throw const ProofError(ProofFailure.garbled);
  if (device != expectDevice) throw const ProofError(ProofFailure.wrongDevice);
  final relay = relayOrigin(currentRelay);
  if (relayOrigin(origin) != relay) throw const ProofError(ProofFailure.wrongRelay);
  final pinned = pinnedEd25519;
  if (pinned == null) throw const ProofError(ProofFailure.notPinned);
  final Uint8List signature;
  try {
    signature = base64Url.decode(base64Url.normalize(sig));
  } on FormatException {
    throw const ProofError(ProofFailure.garbled);
  }
  try {
    // Signed with the origin the PC reported (already checked equal to ours).
    await e2ee.verify(e2ee.hexBytes(pinned), proofMessage(device, e2ee.hexBytes(nonceHex), hostKey, origin), signature);
  } on e2ee.E2eeError {
    throw const ProofError(ProofFailure.badSignature);
  }
  return HostLink(deviceId: device, relay: relay, verified: true, ed25519: pinned, hostKey: hostKey, linkedAt: now ?? DateTime.now());
}
