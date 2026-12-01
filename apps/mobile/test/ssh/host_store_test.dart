import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/host_store.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/host.dart';

class MemKv implements SecureKv {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

/// Generates a throwaway key with the system ssh-keygen, if present.
String? genKey(String dir, {String pass = ''}) {
  final f = '$dir/k${pass.isEmpty ? '' : '_enc'}';
  final r = Process.runSync('ssh-keygen', ['-q', '-t', 'ed25519', '-N', pass, '-C', 'test', '-f', f]);
  if (r.exitCode != 0) return null;
  return File(f).readAsStringSync();
}

SshHost host(String id, {String? keyId, HostAuth auth = HostAuth.password}) =>
    SshHost(id: id, label: 'Box', address: 'vps.example.com', port: 22, username: 'root', auth: auth, keyId: keyId, createdAt: DateTime(2026));

void main() {
  late MemKv kv;
  setUp(() => kv = MemKv());

  group('HostStore', () {
    test('save, update, remove', () async {
      final store = HostStore(kv);
      final id = newSshId();
      await store.save(host(id));
      await store.save(host(id).copyWith(label: 'Prod'));
      expect((await store.all()).single.label, 'Prod');
      await store.remove(id);
      expect(await store.all(), isEmpty);
    });

    test('no secret in the host list', () async {
      final store = HostStore(kv);
      final vault = CredentialVault(kv);
      final id = newSshId();
      await store.save(host(id).copyWith(passwordSaved: true));
      await vault.setPassword(id, 'hunter2-secret');
      expect(kv.m[HostStore.key], isNot(contains('hunter2')));
      expect(await vault.password(id), 'hunter2-secret');
    });

    test('damaged list is reported, not overwritten', () async {
      kv.m[HostStore.key] = '[{"id":"bad"}]';
      final store = HostStore(kv);
      expect(store.all, throwsA(isA<SshStoreDamaged>()));
      await expectLater(store.save(host(newSshId())), throwsA(isA<SshStoreDamaged>()));
      expect(kv.m[HostStore.key], '[{"id":"bad"}]');
    });

    test('rejects hosts that would not parse', () {
      expect(SshHost.fromJson({'id': newSshId(), 'label': '', 'address': 'a;b', 'port': 22, 'user': 'root', 'auth': 'password', 'at': 1}), isNull);
      expect(SshHost.fromJson({'id': newSshId(), 'label': '', 'address': 'a', 'port': 22, 'user': 'ro ot', 'auth': 'password', 'at': 1}), isNull);
    });
  });

  group('CredentialVault keys', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('pygg-ssh-key'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('import shows public facts only and matches ssh-keygen', () async {
      final pem = genKey(dir.path);
      if (pem == null) return markTestSkipped('ssh-keygen not available');
      final vault = CredentialVault(kv);
      final k = await vault.importKey(label: 'laptop', pem: pem);
      expect(k.type, 'ssh-ed25519');
      final want = Process.runSync('ssh-keygen', ['-lf', '${dir.path}/k.pub']).stdout.toString().split(' ')[1];
      expect(k.fingerprint, want);
      expect(k.publicKey, startsWith('ssh-ed25519 AAAA'));
      expect(kv.m[CredentialVault.keysKey], isNot(contains('PRIVATE')));
      expect(await vault.keyPem(k.id), pem);
      await expectLater(vault.importKey(label: 'again', pem: pem), throwsA(isA<KeyImportError>()));
    });

    test('encrypted key needs the right passphrase; saved only on request', () async {
      final pem = genKey(dir.path, pass: 'correct horse');
      if (pem == null) return markTestSkipped('ssh-keygen not available');
      final vault = CredentialVault(kv);
      await expectLater(vault.importKey(label: 'x', pem: pem), throwsA(isA<KeyImportError>()));
      await expectLater(vault.importKey(label: 'x', pem: pem, passphrase: 'wrong'), throwsA(isA<KeyImportError>()));
      final k = await vault.importKey(label: 'x', pem: pem, passphrase: 'correct horse');
      expect(k.encrypted, isTrue);
      expect(k.passphraseSaved, isFalse);
      expect(await vault.keyPassphrase(k.id), isNull);
    });

    test('a key in use cannot be deleted', () async {
      final pem = genKey(dir.path);
      if (pem == null) return markTestSkipped('ssh-keygen not available');
      final vault = CredentialVault(kv);
      final k = await vault.importKey(label: 'x', pem: pem);
      final users = [host(newSshId(), keyId: k.id, auth: HostAuth.key)];
      await expectLater(vault.deleteKey(k.id, hosts: users), throwsA(isA<KeyInUse>()));
      expect(await vault.keyPem(k.id), isNotNull);
      await vault.deleteKey(k.id, hosts: const []);
      expect(await vault.keyPem(k.id), isNull);
      expect(await vault.keys(), isEmpty);
    });

    test('sweep removes secrets of an import that never finished', () async {
      final vault = CredentialVault(kv);
      const id = '0123456789abcdef0123456789abcdef';
      kv.m[CredentialVault.pendingKey] = '["$id"]';
      kv.m['pygg_ssh_key_v1_$id'] = 'PRIVATE';
      kv.m['pygg_ssh_pp_v1_$id'] = 'pp';
      expect(await vault.sweep(), 1);
      expect(kv.m.keys, isEmpty);
    });

    test('sweep keeps everything while the key list is damaged', () async {
      final vault = CredentialVault(kv);
      const id = '0123456789abcdef0123456789abcdef';
      kv.m[CredentialVault.pendingKey] = '["$id"]';
      kv.m['pygg_ssh_key_v1_$id'] = 'PRIVATE';
      kv.m[CredentialVault.keysKey] = '{broken';
      await expectLater(vault.sweep(), throwsA(isA<SshStoreDamaged>()));
      expect(kv.m['pygg_ssh_key_v1_$id'], 'PRIVATE');
    });

    test('a finished import leaves no journal', () async {
      final pem = genKey(dir.path);
      if (pem == null) return markTestSkipped('ssh-keygen not available');
      final vault = CredentialVault(kv);
      final k = await vault.importKey(label: 'x', pem: pem);
      expect(kv.m.containsKey(CredentialVault.pendingKey), isFalse);
      expect(await vault.sweep(), 0);
      expect(await vault.keyPem(k.id), pem);
    });

    test('garbage is refused', () {
      expect(() => inspectKey('hello', null), throwsA(isA<KeyImportError>()));
      expect(() => inspectKey('-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----', null), throwsA(isA<KeyImportError>()));
    });
  });
}
