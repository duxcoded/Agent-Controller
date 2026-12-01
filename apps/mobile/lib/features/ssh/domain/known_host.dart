import 'endpoint.dart';

/// A host key the user checked and trusted for one endpoint.
class KnownHost {
  const KnownHost({required this.endpoint, required this.keyType, required this.fingerprint, required this.trustedAt});
  /// [HostEndpoint.canonical].
  final String endpoint;
  /// e.g. `ssh-ed25519`, `rsa-sha2-512`, `ecdsa-sha2-nistp256`.
  final String keyType;
  /// OpenSSH style: `SHA256:<base64 without padding>`.
  final String fingerprint;
  final DateTime trustedAt;

  Map<String, Object> toJson() => {'type': keyType, 'fp': fingerprint, 'at': trustedAt.millisecondsSinceEpoch};

  static final _fp = RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$');
  static final _type = RegExp(r'^[a-z0-9@.-]{3,64}$');

  /// Null when the entry is malformed; the store treats that as damage.
  static KnownHost? fromJson(String endpoint, Object? v) {
    if (v is! Map || v['type'] is! String || v['fp'] is! String || v['at'] is! int) return null;
    final type = v['type'] as String, fp = v['fp'] as String;
    if (!_type.hasMatch(type) || !_fp.hasMatch(fp)) return null;
    return KnownHost(endpoint: endpoint, keyType: type, fingerprint: fp, trustedAt: DateTime.fromMillisecondsSinceEpoch(v['at'] as int));
  }

  static bool validFingerprint(String fp) => _fp.hasMatch(fp);
}

/// What a host key the server just presented means for this endpoint.
enum HostKeyStatus {
  /// Same type and fingerprint as the one the user trusted.
  trusted,
  /// Nothing pinned for this endpoint yet: ask the user to check it.
  unknown,
  /// A different key (or key type) than the pinned one. Never trusted from the
  /// connect flow; only Forget/Replace in host settings can change it.
  changed,
}

HostKeyStatus judgeHostKey(KnownHost? pinned, String keyType, String fingerprint) {
  if (pinned == null) return HostKeyStatus.unknown;
  final same = pinned.keyType == keyType && _constantTimeEquals(pinned.fingerprint, fingerprint);
  return same ? HostKeyStatus.trusted : HostKeyStatus.changed;
}

bool _constantTimeEquals(String a, String b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return d == 0;
}
