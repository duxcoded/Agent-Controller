import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import '../domain/host.dart';
import 'known_hosts_store.dart';

String newSshId() {
  final r = Random.secure();
  return List.generate(16, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

/// A list in the keystore could not be read. Nothing is overwritten while it
/// is in this state, so a later fix can still recover it.
class SshStoreDamaged implements Exception {
  const SshStoreDamaged(this.what);
  final String what;
  @override
  String toString() => 'Saved $what could not be read.';
}

/// Saved hosts (metadata only) in the OS keystore. Local to this phone; no
/// sync, no telemetry.
class HostStore {
  const HostStore([this.kv = const OsSecureKv()]);
  final SecureKv kv;
  static const key = 'pygg_ssh_hosts_v1';

  Future<List<SshHost>> all() async {
    final raw = await kv.read(key);
    if (raw == null) return [];
    final Object? list;
    try {
      list = jsonDecode(raw);
    } on FormatException {
      throw const SshStoreDamaged('hosts');
    }
    if (list is! List) throw const SshStoreDamaged('hosts');
    final out = <SshHost>[];
    for (final v in list) {
      final h = SshHost.fromJson(v);
      if (h == null) throw const SshStoreDamaged('hosts');
      out.add(h);
    }
    return out;
  }

  Future<void> save(SshHost host) async {
    final list = await all();
    final i = list.indexWhere((h) => h.id == host.id);
    if (i >= 0) {
      list[i] = host;
    } else {
      list.add(host);
    }
    await _write(list);
  }

  Future<void> remove(String id) async {
    final list = await all()..removeWhere((h) => h.id == id);
    await _write(list);
  }

  Future<void> _write(List<SshHost> list) => kv.write(key, jsonEncode([for (final h in list) h.toJson()]));
}

/// Secrets for SSH only, separate from the Pygg E2EE keys: host passwords
/// and private keys (with an optional passphrase), each under its own
/// keystore entry. Metadata for keys is kept in a separate list so the UI can
/// show keys without reading any secret.
class CredentialVault {
  const CredentialVault([this.kv = const OsSecureKv()]);
  final SecureKv kv;
  static const keysKey = 'pygg_ssh_keys_v1';
  static String _pw(String hostId) => 'pygg_ssh_pw_v1_$hostId';
  static String _pem(String keyId) => 'pygg_ssh_key_v1_$keyId';
  static String _pp(String keyId) => 'pygg_ssh_pp_v1_$keyId';

  // ---- host passwords
  Future<String?> password(String hostId) => kv.read(_pw(hostId));
  Future<void> setPassword(String hostId, String password) => kv.write(_pw(hostId), password);
  Future<void> clearPassword(String hostId) => kv.delete(_pw(hostId));

  // ---- keys
  Future<List<SshKeyInfo>> keys() async {
    final raw = await kv.read(keysKey);
    if (raw == null) return [];
    final Object? list;
    try {
      list = jsonDecode(raw);
    } on FormatException {
      throw const SshStoreDamaged('keys');
    }
    if (list is! List) throw const SshStoreDamaged('keys');
    final out = <SshKeyInfo>[];
    for (final v in list) {
      final k = SshKeyInfo.fromJson(v);
      if (k == null) throw const SshStoreDamaged('keys');
      out.add(k);
    }
    return out;
  }

  /// Checks [pem] (with [passphrase] if it is encrypted), then stores it.
  /// The passphrase is kept only when [savePassphrase] is true. Throws
  /// [KeyImportError] with a user-facing reason.
  Future<SshKeyInfo> importKey({required String label, required String pem, String? passphrase, bool savePassphrase = false}) async {
    final info = inspectKey(pem, passphrase);
    final existing = await keys();
    if (existing.any((k) => k.fingerprint == info.fingerprint)) throw const KeyImportError('This key is already in the keychain.');
    final id = newSshId();
    final k = SshKeyInfo(
      id: id,
      label: label.trim().isEmpty ? info.type : label.trim(),
      type: info.type,
      fingerprint: info.fingerprint,
      publicKey: '${info.type} ${info.blob}${label.trim().isEmpty ? '' : ' ${label.trim().replaceAll(RegExp(r'\s+'), '-')}'}',
      encrypted: info.encrypted,
      passphraseSaved: info.encrypted && savePassphrase,
      createdAt: DateTime.now(),
    );
    // Journal, secret, list entry, then clear the journal. A crash part way
    // leaves either nothing listed (and [sweep] removes the secret) or a
    // complete key; never a listed key without its secret.
    await _journal(add: id);
    await kv.write(_pem(id), pem);
    if (k.passphraseSaved) await kv.write(_pp(id), passphrase!);
    await kv.write(keysKey, jsonEncode([...existing.map((e) => e.toJson()), k.toJson()]));
    await _journal(remove: id);
    return k;
  }

  static const pendingKey = 'pygg_ssh_pending_v1';

  Future<Set<String>> _pending() async {
    final raw = await kv.read(pendingKey);
    if (raw == null) return {};
    try {
      final v = jsonDecode(raw);
      return v is List ? {for (final e in v) if (e is String) e} : {};
    } on FormatException {
      return {};
    }
  }

  Future<void> _journal({String? add, String? remove}) async {
    final s = await _pending();
    if (add != null) s.add(add);
    if (remove != null) s.remove(remove);
    if (s.isEmpty) {
      await kv.delete(pendingKey);
    } else {
      await kv.write(pendingKey, jsonEncode(s.toList()));
    }
  }

  /// Removes key secrets whose import never finished. Does nothing while the
  /// key list is unreadable, so a damaged list never costs a key.
  Future<int> sweep() async {
    final pending = await _pending();
    if (pending.isEmpty) return 0;
    final listed = {for (final k in await keys()) k.id};
    var removed = 0;
    for (final id in pending) {
      if (!listed.contains(id)) {
        await kv.delete(_pem(id));
        await kv.delete(_pp(id));
        removed++;
      }
    }
    await kv.delete(pendingKey);
    return removed;
  }

  Future<String?> keyPem(String keyId) => kv.read(_pem(keyId));
  Future<String?> keyPassphrase(String keyId) => kv.read(_pp(keyId));

  /// Removes a key. Refuses while a host still uses it ([KeyInUse]).
  Future<void> deleteKey(String keyId, {required List<SshHost> hosts}) async {
    final users = hosts.where((h) => h.keyId == keyId).toList();
    if (users.isNotEmpty) throw KeyInUse(users);
    final list = await keys()..removeWhere((k) => k.id == keyId);
    await kv.write(keysKey, jsonEncode([for (final k in list) k.toJson()]));
    await kv.delete(_pem(keyId));
    await kv.delete(_pp(keyId));
  }
}

class KeyImportError implements Exception {
  const KeyImportError(this.message);
  final String message;
  @override
  String toString() => message;
}

class KeyInUse implements Exception {
  const KeyInUse(this.hosts);
  final List<SshHost> hosts;
}

/// What a private key is, without keeping it.
class KeyFacts {
  const KeyFacts(this.type, this.blob, this.fingerprint, this.encrypted);
  final String type;
  /// Base64 public key blob.
  final String blob;
  final String fingerprint;
  final bool encrypted;
}

KeyFacts inspectKey(String pem, String? passphrase) {
  if (!pem.contains('PRIVATE KEY-----')) throw const KeyImportError('Paste an OpenSSH or PEM private key.');
  final bool encrypted;
  try {
    encrypted = SSHKeyPair.isEncryptedPem(pem);
  } catch (_) {
    throw const KeyImportError('This key format is not supported.');
  }
  if (encrypted && (passphrase == null || passphrase.isEmpty)) throw const KeyImportError('This key has a passphrase. Enter it to check the key.');
  final List<SSHKeyPair> pairs;
  try {
    pairs = SSHKeyPair.fromPem(pem, encrypted ? passphrase : null);
  } on UnsupportedError {
    throw const KeyImportError('This key type is not supported.');
  } catch (_) {
    throw KeyImportError(encrypted ? 'Wrong passphrase, or the key is damaged.' : 'The key could not be read.');
  }
  if (pairs.isEmpty) throw const KeyImportError('No key found.');
  final blob = pairs.first.toPublicKey().encode();
  final type = _blobType(blob);
  if (type == 'ssh-dss') throw const KeyImportError('DSA keys are not supported.');
  final fp = 'SHA256:${base64.encode(sha256.convert(blob).bytes).replaceAll('=', '')}';
  return KeyFacts(type, base64.encode(blob), fp, encrypted);
}

String _blobType(Uint8List blob) {
  if (blob.length < 4) return 'unknown';
  final n = ByteData.sublistView(blob).getUint32(0);
  if (n > 64 || blob.length < 4 + n) return 'unknown';
  return ascii.decode(blob.sublist(4, 4 + n), allowInvalid: true);
}
