// Server logs against the real fixture shell (BusyBox sh + tail).
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/endpoint.dart';
import 'package:pygg_sync/features/ssh/domain/log_source.dart';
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

Future<void> until(bool Function() f, {Duration within = const Duration(seconds: 8), String what = ''}) async {
  final end = DateTime.now().add(within);
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out: $what');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  serializeOnFixture();
  final f = File('tool/ssh-fixture/.state/env');
  final env = f.existsSync() ? {for (final l in f.readAsLinesSync()) if (l.contains('=')) l.substring(0, l.indexOf('=')): l.substring(l.indexOf('=') + 1)} : null;
  final skip = env == null ? 'fixture down' : null;
  late DartsshTransport t;

  setUp(() async {
    if (env == null) return;
    final ep = HostEndpoint.parse('127.0.0.1', int.parse(env['PYGG_SSH_PORT']!));
    t = DartsshTransport();
    await t.connect(ep, PasswordAuth('pygg', env['PYGG_SSH_PASSWORD']!), HostKeyVerifier(endpoint: ep, store: KnownHostsStore(MemKv()), prompt: (_, __, ___) async => true));
    await t.exec('rm -rf ~/logtest ~/pwned ~/pwned2; mkdir -p ~/logtest');
  });
  tearDown(() async {
    if (env == null) return;
    await t.exec('rm -rf ~/logtest');
    t.close();
  });

  Future<(List<String>, List<String>, ExecStream)> follow(LogSource s) async {
    final out = <String>[], err = <String>[];
    final st = await t.stream(s.command());
    st.stdout.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen(out.add);
    st.stderr.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen(err.add);
    return (out, err, st);
  }

  test('follows a file: history first, then new lines as they are written', () async {
    await t.exec(r'for i in $(seq 1 15); do echo "old $i" >> ~/logtest/app.log; done');
    final (out, _, st) = await follow(const LogSource(id: 'a', kind: LogKind.file, target: '~/logtest/app.log', lines: 10));
    await until(() => out.length >= 10, what: 'history');
    expect(out.first, 'old 6', reason: 'only the last N lines');
    await t.exec(r'echo "ERROR new line" >> ~/logtest/app.log');
    await until(() => out.contains('ERROR new line'), what: 'live line');
    st.close();
  }, skip: skip);

  test('shell syntax in a path stays a path (real shell): nothing runs', () async {
    // A file whose name contains $(...), quotes and spaces.
    // (No '/' in it: a file name cannot contain one.)
    const name = r"weird $(touch pwned) `touch pwned2` 'q' b.log";
    final writeCmd = "printf 'inside\\n' > ~/logtest/${LogSource.quote(name)}";
    final w = await t.exec(writeCmd);
    expect(w.ok, isTrue, reason: 'write: ${w.exitCode} ${w.stderr}');
    expect((await t.exec('ls ~/pwned ~/pwned2 ~/logtest/pwned 2>/dev/null | wc -l')).stdout.trim(), '0', reason: 'creating the file ran nothing');
    final (out, err, st) = await follow(const LogSource(id: 'w', kind: LogKind.file, target: '~/logtest/$name'));
    await until(() => out.contains('inside'), what: 'read the oddly named file: $err');
    expect((await t.exec('ls ~/pwned ~/pwned2 ~/logtest/pwned 2>/dev/null | wc -l')).stdout.trim(), '0', reason: 'following it ran nothing');
    st.close();
  }, skip: skip);

  test('missing file and missing tool are reported (stderr is merged in the PTY)', () async {
    final (out, _, st) = await follow(const LogSource(id: 'm', kind: LogKind.file, target: '/var/log/does-not-exist.log'));
    await until(() => out.isNotEmpty, what: 'tail error');
    expect(out.join(' ').toLowerCase(), anyOf(contains('no such file'), contains("can't open"), contains('cannot open')));
    st.close();
    final (out2, _, st2) = await follow(const LogSource(id: 'd', kind: LogKind.docker, target: 'web'));
    expect(await st2.exitCode, isNot(0));
    expect(out2.join(' ').toLowerCase(), contains('not found'));
  }, skip: skip);

  test('close stops the command on the host', () async {
    await t.exec('echo a > ~/logtest/c.log');
    final (out, _, st) = await follow(const LogSource(id: 'c', kind: LogKind.file, target: '~/logtest/c.log'));
    await until(() => out.isNotEmpty);
    st.close();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    final ps = await t.exec("ps -o pid,args | grep 'c.log' | grep -v grep");
    expect(ps.stdout.trim(), isEmpty, reason: ps.stdout);
  }, skip: skip);
}
