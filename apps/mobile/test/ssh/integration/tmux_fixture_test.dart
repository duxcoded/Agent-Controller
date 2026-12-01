// tmux against the real fixture (tmux 3.5a). Skipped when it is down.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/endpoint.dart';
import 'package:pygg_sync/features/ssh/engine/dartssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/host_key_verifier.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/tmux.dart';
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

String shellQuote(String s) => "'${s.replaceAll("'", "'\\''")}'";

void main() {
  serializeOnFixture();
  final f = File('tool/ssh-fixture/.state/env');
  final env = f.existsSync() ? {for (final l in f.readAsLinesSync()) if (l.contains('=')) l.substring(0, l.indexOf('=')): l.substring(l.indexOf('=') + 1)} : null;
  final skip = env == null ? 'fixture down' : null;
  final store = KnownHostsStore(MemKv());

  Future<DartsshTransport> connect() async {
    final ep = HostEndpoint.parse('127.0.0.1', int.parse(env!['PYGG_SSH_PORT']!));
    final t = DartsshTransport();
    await t.connect(ep, PasswordAuth('pygg', env['PYGG_SSH_PASSWORD']!), HostKeyVerifier(endpoint: ep, store: store, prompt: (_, __, ___) async => true));
    return t;
  }

  test('probe, create, list, attach in a PTY, detach by closing, end', () async {
    final t = await connect();
    final tmux = TmuxClient(t.exec);
    expect(await tmux.probe(), isA<TmuxReady>().having((r) => r.version, 'version', '3.5a'));

    final name = TmuxName.suggest();
    await tmux.create(name);
    await expectLater(tmux.create(name), throwsA(isA<TmuxError>().having((e) => e.message, 'msg', contains('already exists'))));
    final s = (await tmux.list()).firstWhere((x) => x.name == name);
    expect(s.attached, 0);

    // Attach in a PTY (second connection, as the app does).
    final t2 = await connect();
    final pty = await t2.openPty(cols: 60, rows: 20, command: TmuxCommands.attach(name));
    final out = StringBuffer();
    final sub = pty.output.listen((b) => out.write(utf8.decode(b, allowMalformed: true)));
    pty.write(utf8.encode('echo inside-\$((40+2))\r'));
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(out.toString(), contains('inside-42'));
    expect((await tmux.list()).firstWhere((x) => x.name == name).attached, 1);

    // Closing the tab detaches: the session and its shell stay.
    await sub.cancel();
    pty.close();
    t2.close();
    await Future<void>.delayed(const Duration(milliseconds: 800));
    final after = (await tmux.list()).firstWhere((x) => x.name == name);
    expect(after.attached, 0);
    expect(await tmux.confirm(s), isNotNull);

    await tmux.kill(after);
    expect((await tmux.list()).where((x) => x.name == name), isEmpty);
    expect(await tmux.confirm(s), isNull);
    t.close();
  }, skip: skip);

  test('exact-name attach: "web" never lands in "web2"', () async {
    final t = await connect();
    final tmux = TmuxClient(t.exec);
    final base = TmuxName.suggest();
    await tmux.create('${base}2');
    final r = await t.exec(TmuxCommands.kill(base));
    expect(r.ok, isFalse, reason: 'kill of a missing exact name must fail, not hit ${base}2');
    expect((await tmux.list()).where((x) => x.name == '${base}2'), hasLength(1));
    await tmux.kill((await tmux.list()).firstWhere((x) => x.name == '${base}2'));
    t.close();
  }, skip: skip);

  test('attach-same: only the very same session (gone or recreated under the name → exit 75)', () async {
    final t = await connect();
    final tmux = TmuxClient(t.exec);
    final name = TmuxName.suggest();
    await tmux.create(name);
    final first = (await tmux.list()).firstWhere((x) => x.name == name);
    final created = await t.exec(TmuxCommands.createdOf(name));
    expect(int.parse(created.stdout.trim()), first.created.millisecondsSinceEpoch ~/ 1000);
    // Right identity: passes the check and tries to attach (no terminal here, so tmux itself refuses).
    final ok = await t.exec(TmuxCommands.attachSame(name, first.created));
    expect(ok.exitCode, isNot(TmuxCommands.goneExit), reason: ok.stdout + ok.stderr);
    // Recreated under the same name a second later: a different session.
    await tmux.kill(first);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await tmux.create(name);
    final again = await t.exec(TmuxCommands.attachSame(name, first.created));
    expect(again.exitCode, TmuxCommands.goneExit);
    expect(again.stdout, contains('ended or was replaced'));
    // Gone entirely.
    await tmux.kill((await tmux.list()).firstWhere((x) => x.name == name));
    expect((await t.exec(TmuxCommands.attachSame(name, first.created))).exitCode, TmuxCommands.goneExit);
    // tmux itself fails for another reason (here: an unsafe socket folder):
    // not "gone", just unknown, so the app tries again instead of forgetting.
    final odd = await t.exec('d=/tmp/pygg-odd-\$\$; mkdir -p "\$d/tmux-\$(id -u)"; chmod 777 "\$d/tmux-\$(id -u)"; '
        'TMUX_TMPDIR="\$d" sh -c ${shellQuote(TmuxCommands.attachSame(name, first.created))}; r=\$?; rm -rf "\$d"; exit \$r');
    expect(odd.exitCode, TmuxCommands.checkFailedExit, reason: odd.stdout + odd.stderr);
    expect(odd.stdout, contains('could not check'));
    t.close();
  }, skip: skip);

  test('a hostile session name is listed but never used in a command', () async {
    final t = await connect();
    // Created by "someone else" on the host, with shell metacharacters.
    const evil = r"x;touch /tmp/pwned;'";
    await t.exec("tmux new-session -d -s 'x;touch /tmp/pwned;'\\'''");
    final tmux = TmuxClient(t.exec);
    final s = (await tmux.list()).firstWhere((x) => x.name == evil);
    expect(s.manageable, isFalse);
    expect(() => TmuxCommands.attach(s.name), throwsArgumentError);
    expect(() => TmuxCommands.kill(s.name), throwsArgumentError);
    expect((await t.exec('test -e /tmp/pwned && echo yes || echo no')).stdout.trim(), 'no');
    await t.exec("tmux kill-session -t '=x;touch /tmp/pwned;'\\'''");
    t.close();
  }, skip: skip);
}
