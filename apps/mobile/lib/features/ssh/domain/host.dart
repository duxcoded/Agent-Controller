import 'endpoint.dart';
import 'host_link.dart';
import 'log_source.dart';

enum HostAuth { password, key }

/// A saved SSH host. Metadata only: the password or private key lives in the
/// [CredentialVault] under an opaque id, never in this record.
class SshHost {
  const SshHost({
    required this.id,
    required this.label,
    required this.address,
    required this.port,
    required this.username,
    required this.auth,
    this.keyId,
    this.passwordSaved = false,
    required this.createdAt,
    this.lastConnectedAt,
    this.link,
    this.logs = const [],
  });

  final String id;
  final String label;
  final String address;
  final int port;
  final String username;
  final HostAuth auth;
  /// Keychain entry for [HostAuth.key].
  final String? keyId;
  /// For [HostAuth.password]: whether a password is kept in the vault for
  /// this host (otherwise it is asked on every connect).
  final bool passwordSaved;
  final DateTime createdAt;
  final DateTime? lastConnectedAt;
  /// Linked paired PC, if any (metadata only; see host_link.dart).
  final HostLink? link;
  /// Logs the user watches on this host (Logs screen).
  final List<LogSource> logs;

  HostEndpoint get endpoint => HostEndpoint.parse(address, port);
  String get title => label.isNotEmpty ? label : '$username@$address';
  String get subtitle => '$username@${endpoint.canonical}';

  SshHost copyWith({String? label, String? address, int? port, String? username, HostAuth? auth, String? keyId, bool clearKey = false, bool? passwordSaved, DateTime? lastConnectedAt, HostLink? link, bool unlink = false, List<LogSource>? logs}) => SshHost(
        id: id,
        label: label ?? this.label,
        address: address ?? this.address,
        port: port ?? this.port,
        username: username ?? this.username,
        auth: auth ?? this.auth,
        keyId: clearKey ? null : (keyId ?? this.keyId),
        passwordSaved: passwordSaved ?? this.passwordSaved,
        createdAt: createdAt,
        lastConnectedAt: lastConnectedAt ?? this.lastConnectedAt,
        link: unlink ? null : (link ?? this.link),
        logs: logs ?? this.logs,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'label': label,
        'address': address,
        'port': port,
        'user': username,
        'auth': auth.name,
        if (keyId != null) 'key': keyId,
        'pw': passwordSaved,
        'at': createdAt.millisecondsSinceEpoch,
        if (lastConnectedAt != null) 'last': lastConnectedAt!.millisecondsSinceEpoch,
        if (link != null) 'link': link!.toJson(),
        if (logs.isNotEmpty) 'logs': [for (final l in logs) l.toJson()],
      };

  static final _id = RegExp(r'^[a-f0-9]{32}$');
  static final _user = RegExp(r'^[^\s:@/]{1,64}$');

  /// Null when malformed (the store treats that as damage).
  static SshHost? fromJson(Object? v) {
    if (v is! Map) return null;
    final id = v['id'], label = v['label'], address = v['address'], port = v['port'], user = v['user'], auth = v['auth'], at = v['at'];
    if (id is! String || !_id.hasMatch(id) || label is! String || label.length > 80) return null;
    if (address is! String || port is! int || user is! String || !_user.hasMatch(user) || at is! int) return null;
    final a = HostAuth.values.where((e) => e.name == auth).firstOrNull;
    if (a == null) return null;
    final key = v['key'];
    if (key != null && (key is! String || !_id.hasMatch(key))) return null;
    try {
      HostEndpoint.parse(address, port);
    } on EndpointError {
      return null;
    }
    final last = v['last'];
    final rawLink = v['link'];
    final link = rawLink == null ? null : HostLink.fromJson(rawLink);
    if (rawLink != null && link == null) return null;
    final rawLogs = v['logs'];
    final logs = <LogSource>[];
    if (rawLogs != null) {
      if (rawLogs is! List || rawLogs.length > 50) return null;
      for (final r in rawLogs) {
        final l = LogSource.fromJson(r);
        if (l == null) return null;
        logs.add(l);
      }
    }
    return SshHost(
      id: id,
      label: label,
      address: address,
      port: port,
      username: user,
      auth: a,
      keyId: key as String?,
      passwordSaved: v['pw'] == true,
      createdAt: DateTime.fromMillisecondsSinceEpoch(at),
      lastConnectedAt: last is int ? DateTime.fromMillisecondsSinceEpoch(last) : null,
      link: link,
      logs: logs,
    );
  }

  static bool validUsername(String s) => _user.hasMatch(s);
}

/// A private key in the keychain: metadata here, key text in the vault.
class SshKeyInfo {
  const SshKeyInfo({required this.id, required this.label, required this.type, required this.fingerprint, required this.publicKey, required this.encrypted, required this.passphraseSaved, required this.createdAt});
  final String id;
  final String label;
  /// Public key algorithm, e.g. `ssh-ed25519`, `ssh-rsa`.
  final String type;
  /// `SHA256:…` of the public key, as `ssh-keygen -lf` shows it.
  final String fingerprint;
  /// One authorized_keys line, safe to copy and share.
  final String publicKey;
  final bool encrypted;
  final bool passphraseSaved;
  final DateTime createdAt;

  Map<String, Object> toJson() => {
        'id': id,
        'label': label,
        'type': type,
        'fp': fingerprint,
        'pub': publicKey,
        'enc': encrypted,
        'pp': passphraseSaved,
        'at': createdAt.millisecondsSinceEpoch,
      };

  static SshKeyInfo? fromJson(Object? v) {
    if (v is! Map) return null;
    final id = v['id'], label = v['label'], type = v['type'], fp = v['fp'], pub = v['pub'], at = v['at'];
    if (id is! String || !SshHost._id.hasMatch(id) || label is! String || type is! String || fp is! String || pub is! String || at is! int) return null;
    return SshKeyInfo(id: id, label: label, type: type, fingerprint: fp, publicKey: pub, encrypted: v['enc'] == true, passphraseSaved: v['pp'] == true, createdAt: DateTime.fromMillisecondsSinceEpoch(at));
  }
}
