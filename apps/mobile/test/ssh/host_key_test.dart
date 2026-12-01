import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/endpoint.dart';
import 'package:pygg_sync/features/ssh/domain/known_host.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:pygg_sync/features/ssh/engine/dartssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/host_key_verifier.dart';

class MemKv implements SecureKv {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

const fpA = 'SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s';
const fpB = 'SHA256:47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU';

void main() {
  group('HostEndpoint.parse', () {
    test('host names are lowercased and trailing dot dropped', () {
      expect(HostEndpoint.parse(' VPS.Example.com. ', 22).canonical, 'vps.example.com:22');
    });
    test('IPv4', () {
      expect(HostEndpoint.parse('10.0.0.5', 2222).canonical, '10.0.0.5:2222');
      for (final bad in ['256.1.1.1', '1.2.3', '01.2.3.4', '1.2.3.4.5']) {
        expect(() => HostEndpoint.parse(bad, 22), throwsA(isA<EndpointError>()), reason: bad);
      }
    });
    test('IPv6 with and without brackets', () {
      expect(HostEndpoint.parse('[::1]', 22).canonical, '[::1]:22');
      expect(HostEndpoint.parse('2001:DB8::1', 22).canonical, '[2001:db8::1]:22');
      expect(HostEndpoint.parse('::ffff:192.168.1.1', 22).isIpv6, isTrue);
      for (final bad in ['1::2::3', '2001:db8::g', 'fe80::1%wlan0', '1:2:3:4:5:6:7:8:9']) {
        expect(() => HostEndpoint.parse(bad, 22), throwsA(isA<EndpointError>()), reason: bad);
      }
    });
    test('ports', () {
      expect(() => HostEndpoint.parse('a', 0), throwsA(isA<EndpointError>()));
      expect(() => HostEndpoint.parse('a', 65536), throwsA(isA<EndpointError>()));
    });
    test('nothing shell-like gets through', () {
      for (final bad in ['host;rm -rf /', 'root@host', 'ssh://host', 'a b', r'$(id)', 'ho\nst', 'ho\tst','-oProxyCommand=x', '']) {
        expect(() => HostEndpoint.parse(bad, 22), throwsA(isA<EndpointError>()), reason: bad);
      }
    });
  });

  group('judgeHostKey', () {
    final pinned = KnownHost(endpoint: 'h:22', keyType: 'ssh-ed25519', fingerprint: fpA, trustedAt: DateTime(2026));
    test('unknown / trusted / changed', () {
      expect(judgeHostKey(null, 'ssh-ed25519', fpA), HostKeyStatus.unknown);
      expect(judgeHostKey(pinned, 'ssh-ed25519', fpA), HostKeyStatus.trusted);
      expect(judgeHostKey(pinned, 'ssh-ed25519', fpB), HostKeyStatus.changed);
      expect(judgeHostKey(pinned, 'rsa-sha2-512', fpA), HostKeyStatus.changed);
    });
  });

  group('HostKeyVerifier', () {
    late MemKv kv;
    late KnownHostsStore store;
    final ep = HostEndpoint.parse('vps.example.com', 22);
    var prompts = 0;
    HostKeyVerifier verifier(bool answer) => HostKeyVerifier(endpoint: ep, store: store, prompt: (_, __, ___) async {
          prompts++;
          return answer;
        });
    setUp(() {
      kv = MemKv();
      store = KnownHostsStore(kv);
      prompts = 0;
    });

    test('first key: user trusts → pinned', () async {
      final v = verifier(true);
      expect(await v('ssh-ed25519', utf8.encode(fpA)), isTrue);
      expect(prompts, 1);
      expect((await store.lookup(ep.canonical))!.fingerprint, fpA);
    });

    test('first key: user declines → refused, nothing pinned', () async {
      final v = verifier(false);
      expect(await v('ssh-ed25519', utf8.encode(fpA)), isFalse);
      expect(v.refusal, HostKeyRefusal.declined);
      expect(await store.lookup(ep.canonical), isNull);
    });

    test('same key later → no prompt', () async {
      await verifier(true)('ssh-ed25519', utf8.encode(fpA));
      prompts = 0;
      expect(await verifier(true)('ssh-ed25519', utf8.encode(fpA)), isTrue);
      expect(prompts, 0);
    });

    test('changed key → refused without asking, pin untouched', () async {
      await verifier(true)('ssh-ed25519', utf8.encode(fpA));
      prompts = 0;
      final v = verifier(true);
      expect(await v('ssh-ed25519', utf8.encode(fpB)), isFalse);
      expect(v.refusal, HostKeyRefusal.changed);
      expect(v.seenFingerprint, fpB);
      expect(prompts, 0);
      expect((await store.lookup(ep.canonical))!.fingerprint, fpA);
    });

    test('damaged store → refused, not treated as first contact', () async {
      kv.m[KnownHostsStore.key] = '{not json';
      final v = verifier(true);
      expect(await v('ssh-ed25519', utf8.encode(fpA)), isFalse);
      expect(v.refusal, HostKeyRefusal.damagedStore);
      expect(prompts, 0);

      kv.m[KnownHostsStore.key] = jsonEncode({'vps.example.com:22': {'type': 'ssh-ed25519', 'fp': 'garbage', 'at': 1}});
      expect(await verifier(true)('ssh-ed25519', utf8.encode(fpA)), isFalse);
      expect(prompts, 0);
    });

    test('malformed fingerprint from library → refused', () async {
      final v = verifier(true);
      expect(await v('ssh-ed25519', utf8.encode('MD5:aa:bb')), isFalse);
      expect(v.refusal, HostKeyRefusal.malformed);
      expect(prompts, 0);
    });

    test('store will not overwrite a different pinned key', () async {
      await store.trust(KnownHost(endpoint: 'h:22', keyType: 'ssh-ed25519', fingerprint: fpA, trustedAt: DateTime(2026)));
      expect(() => store.trust(KnownHost(endpoint: 'h:22', keyType: 'ssh-ed25519', fingerprint: fpB, trustedAt: DateTime(2026))), throwsStateError);
    });
  });

  test('cipher order: fast and modern first, no CBC, no SHA-1 MAC', () {
    final a = DartsshTransport.algorithms;
    // AES-GCM measured ~0.7 MB/s in dartssh2 vs ~18 for ChaCha20 (S0).
    expect(a.cipher.first, SSHCipherType.chacha20poly1305);
    expect(a.cipher.indexOf(SSHCipherType.aes256gcm), greaterThan(a.cipher.indexOf(SSHCipherType.aes128ctr)));
    expect(a.cipher.map((c) => c.name).where((n) => n.contains('cbc')), isEmpty);
    expect(a.mac.map((m) => m.name).where((n) => n.contains('sha1') || n.contains('md5')), isEmpty);
    expect(a.kex.map((k) => k.name).where((n) => n.contains('sha1')), isEmpty);
  });

  test('no code turns host key checking off', () {
    final hits = Directory('lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart')).where((f) {
      final s = f.readAsStringSync();
      return s.contains('disableHostkeyVerification') || s.contains('agentHandler:');
    }).map((f) => f.path).toList();
    expect(hits, isEmpty);
  });
}
