// Real OpenSSH, real sockets. Runs only when the disposable fixture is up:
//   bash tool/ssh-fixture/fixture.sh up
//   flutter test test/ssh/integration
//   bash tool/ssh-fixture/fixture.sh down
// Skipped otherwise, so CI without Docker stays green.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/endpoint.dart';
import 'package:pygg_sync/features/ssh/engine/dartssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/host_key_verifier.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_transport.dart';
import 'fixture_lock.dart';

class MemKv implements SecureKv {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

/// Counts how often the library asks for the password.
class CountingPassword extends PasswordAuth {
  CountingPassword(super.username, super.password);
  int reads = 0;
  @override
  String get password {
    reads++;
    return super.password;
  }
}

/// Git Bash writes `/f/x`; Dart on Windows wants `F:/x`.
String nativePath(String p) {
  final m = RegExp(r'^/([a-zA-Z])/(.*)$').firstMatch(p);
  return Platform.isWindows && m != null ? '${m[1]!.toUpperCase()}:/${m[2]}' : p;
}

Map<String, String>? loadEnv() {
  final f = File(Platform.environment['PYGG_SSH_ENV'] ?? 'tool/ssh-fixture/.state/env');
  if (!f.existsSync()) return null;
  return {for (final l in f.readAsLinesSync()) if (l.contains('=')) l.substring(0, l.indexOf('=')): l.substring(l.indexOf('=') + 1)};
}

/// Collects PTY output and decodes it as one UTF-8 stream (packets may split
/// a character), so tests can wait for text.
class Screen {
  Screen(PtyChannel pty) {
    _sub = pty.output.listen(bytes.addAll);
  }
  final bytes = <int>[];
  late final StreamSubscription<Uint8List> _sub;
  String get text => utf8.decode(bytes, allowMalformed: true);
  Future<void> waitFor(Pattern p, {Duration timeout = const Duration(seconds: 10)}) async {
    final end = DateTime.now().add(timeout);
    while (!text.contains(p)) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for $p; got: ${text.length > 400 ? text.substring(text.length - 400) : text}');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<void> cancel() => _sub.cancel();
}

void main() {
  serializeOnFixture();
  final env = loadEnv();
  final skip = env == null ? 'SSH fixture not running (tool/ssh-fixture/fixture.sh up)' : null;
  late HostEndpoint ep;
  late KnownHostsStore store;
  var prompts = <String>[];

  HostKeyVerifier verifier({bool trust = true}) => HostKeyVerifier(
      endpoint: ep,
      store: store,
      prompt: (_, type, fp) async {
        prompts.add('$type $fp');
        return trust;
      });

  Future<DartsshTransport> connect(SshAuth auth, {bool trust = true}) async {
    final t = DartsshTransport(connectTimeout: const Duration(seconds: 5));
    await t.connect(ep, auth, verifier(trust: trust));
    return t;
  }

  setUpAll(() {
    if (env == null) return;
    ep = HostEndpoint.parse(env['PYGG_SSH_HOST']!, int.parse(env['PYGG_SSH_PORT']!));
    store = KnownHostsStore(MemKv());
  });
  setUp(() => prompts = []);

  String user() => env!['PYGG_SSH_USER']!;
  String pass() => env!['PYGG_SSH_PASSWORD']!;
  String key(String k) => File(nativePath(env![k]!)).readAsStringSync();

  test('first contact: user declines → no password is ever read', () async {
    final auth = CountingPassword(user(), pass());
    await expectLater(connect(auth, trust: false), throwsA(isA<SshError>().having((e) => e.kind, 'kind', SshFailure.hostKeyUnknownDeclined)));
    expect(prompts, hasLength(1));
    expect(auth.reads, 0);
    expect(await store.lookup(ep.canonical), isNull);
  }, skip: skip);

  test('first contact: trust, password login, PTY round trip, resize', () async {
    final auth = CountingPassword(user(), pass());
    final t = await connect(auth);
    expect(prompts.single, matches(RegExp(r'^ssh-ed25519 SHA256:[A-Za-z0-9+/]{43}$')));
    expect(auth.reads, 1);
    final pty = await t.openPty(cols: 80, rows: 24);
    final s = Screen(pty);
    pty.write(utf8.encode('echo pygg-\$((6*7)); stty size\n'));
    await s.waitFor('pygg-42');
    await s.waitFor('24 80');
    pty.resize(100, 30);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    pty.write(utf8.encode('stty size; echo \$TERM\n'));
    await s.waitFor('30 100');
    await s.waitFor('xterm-256color');
    await s.cancel();
    t.close();
  }, skip: skip);

  test('time spent reading the host key prompt does not count toward the connect timeout', () async {
    // Found on the phone: dartssh2's handshakeTimeout included the prompt,
    // so checking a fingerprint for >15 s dropped the connection.
    final fresh = KnownHostsStore(MemKv());
    final t = DartsshTransport(connectTimeout: const Duration(seconds: 2));
    await t.connect(
        ep,
        PasswordAuth(user(), pass()),
        HostKeyVerifier(
            endpoint: ep,
            store: fresh,
            prompt: (_, __, ___) async {
              await Future<void>.delayed(const Duration(seconds: 4));
              return true;
            }));
    t.close();
  }, skip: skip);

  test('pinned key: no prompt on reconnect', () async {
    final t = await connect(PasswordAuth(user(), pass()));
    expect(prompts, isEmpty);
    t.close();
  }, skip: skip);

  test('wrong password → authRejected, asked once (no auto retry)', () async {
    final auth = CountingPassword(user(), 'wrong-${pass()}');
    await expectLater(connect(auth), throwsA(isA<SshError>().having((e) => e.kind, 'kind', SshFailure.authRejected)));
    expect(auth.reads, 1);
  }, skip: skip);

  test('Ed25519 key, plain and encrypted', () async {
    final t1 = await connect(PrivateKeyAuth(user(), key('PYGG_SSH_KEY')));
    t1.close();
    final t2 = await connect(PrivateKeyAuth(user(), key('PYGG_SSH_KEY_ENC'), passphrase: env!['PYGG_SSH_KEY_ENC_PASS']));
    t2.close();
  }, skip: skip);

  test('encrypted key, wrong passphrase → badKey before connecting further', () async {
    await expectLater(connect(PrivateKeyAuth(user(), key('PYGG_SSH_KEY_ENC'), passphrase: 'nope')),
        throwsA(isA<SshError>().having((e) => e.kind, 'kind', SshFailure.badKey)));
  }, skip: skip);

  test('UTF-8: Vietnamese, CJK, emoji survive the byte stream', () async {
    final t = await connect(PasswordAuth(user(), pass()));
    final pty = await t.openPty(cols: 80, rows: 24);
    final s = Screen(pty);
    pty.write(utf8.encode("export LANG=C.UTF-8; printf 'OUT:%s\\n' 'Tiếng Việt đã xong 日本語 🚀'\n"));
    await s.waitFor('OUT:Tiếng Việt đã xong 日本語 🚀');
    await s.cancel();
    t.close();
  }, skip: skip);

  test('tmux runs and keeps a session across disconnect', () async {
    var t = await connect(PasswordAuth(user(), pass()));
    var pty = await t.openPty(cols: 80, rows: 24);
    var s = Screen(pty);
    pty.write(utf8.encode('tmux new-session -d -s pyggspike "sleep 600"; tmux ls\n'));
    await s.waitFor('pyggspike:');
    await s.cancel();
    t.close();
    t = await connect(PasswordAuth(user(), pass()));
    pty = await t.openPty(cols: 80, rows: 24);
    s = Screen(pty);
    pty.write(utf8.encode('tmux ls; tmux kill-session -t pyggspike\n'));
    await s.waitFor('pyggspike:');
    await s.cancel();
    t.close();
  }, skip: skip);

  // Last: it replaces the fixture's host key.
  test('host key replaced (MITM) → blocked before authentication', () async {
    // Keep the original key aside and put it back afterwards, so a phone
    // that trusted the fixture is not left facing a changed key.
    addTearDown(() async {
      await Process.run('docker', ['exec', 'pygg-ssh-fixture', 'sh', '-c', 'cp /tmp/hk /etc/ssh/ssh_host_ed25519_key && cp /tmp/hk.pub /etc/ssh/ssh_host_ed25519_key.pub && kill -HUP 1']);
      await Future<void>.delayed(const Duration(seconds: 1));
    });
    final rotate = await Process.run('docker', ['exec', 'pygg-ssh-fixture', 'sh', '-c', 'cp /etc/ssh/ssh_host_ed25519_key /tmp/hk && cp /etc/ssh/ssh_host_ed25519_key.pub /tmp/hk.pub && rm -f /etc/ssh/ssh_host_ed25519_key* && ssh-keygen -q -t ed25519 -N "" -f /etc/ssh/ssh_host_ed25519_key && kill -HUP 1']);
    expect(rotate.exitCode, 0, reason: '${rotate.stderr}');
    // sshd caches host keys (OpenSSH >= 9.8); HUP makes it re-exec and reload.
    await Future<void>.delayed(const Duration(seconds: 1));
    final before = (await Process.run('docker', ['logs', 'pygg-ssh-fixture'])).stderr.toString().split('\n').length;

    final auth = CountingPassword(user(), pass());
    await expectLater(connect(auth), throwsA(isA<SshError>().having((e) => e.kind, 'kind', SshFailure.hostKeyChanged)));
    expect(prompts, isEmpty, reason: 'a changed key must not offer a trust prompt');
    expect(auth.reads, 0, reason: 'password must not be read after a key mismatch');

    await Future<void>.delayed(const Duration(milliseconds: 300));
    final log = (await Process.run('docker', ['logs', 'pygg-ssh-fixture'])).stderr.toString().split('\n').skip(before - 1).join('\n');
    expect(log, isNot(contains('Failed password')));
    expect(log, isNot(contains('Accepted')));
    expect(log, isNot(contains('Failed publickey')));
    expect(log, isNot(contains('userauth')));

    // Key is a different ed25519 key: also refused with a key the server accepts.
    await expectLater(connect(PrivateKeyAuth(user(), key('PYGG_SSH_KEY'))),
        throwsA(isA<SshError>().having((e) => e.kind, 'kind', SshFailure.hostKeyChanged)));
  }, skip: skip);
}
