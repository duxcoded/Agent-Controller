// A frozen network, for real: `docker pause` stops the fixture mid-session
// (like a dead Wi-Fi or a 4G handover), then `docker unpause` brings it back.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/endpoint.dart';
import 'package:pygg_sync/features/ssh/engine/dartssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/host_key_verifier.dart';
import 'package:pygg_sync/features/ssh/engine/link_health.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/terminal_session_controller.dart';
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

Future<void> until(bool Function() f, {required Duration within, String? what}) async {
  final end = DateTime.now().add(within);
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('timed out: ${what ?? ''}');
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

void main() {
  serializeOnFixture();
  final f = File('tool/ssh-fixture/.state/env');
  final env = f.existsSync() ? {for (final l in f.readAsLinesSync()) if (l.contains('=')) l.substring(0, l.indexOf('=')): l.substring(l.indexOf('=') + 1)} : null;
  final skip = env == null ? 'fixture down' : null;

  tearDown(() async {
    await Process.run('docker', ['unpause', 'pygg-ssh-fixture']);
  });

  test('freeze → stalled → lost → tmux tab reattaches by itself; session and its program survive', () async {
    final ep = HostEndpoint.parse('127.0.0.1', int.parse(env!['PYGG_SSH_PORT']!));
    final store = KnownHostsStore(MemKv());
    final auth = PasswordAuth('pygg', env['PYGG_SSH_PASSWORD']!);
    HostKeyVerifier v() => HostKeyVerifier(endpoint: ep, store: store, prompt: (_, __, ___) async => true);

    // A tmux session with a program that keeps counting.
    final admin = DartsshTransport();
    await admin.connect(ep, auth, v());
    final name = TmuxName.suggest();
    await admin.exec("tmux new-session -d -s '$name' 'i=0; while true; do i=\$((i+1)); echo tick \$i; sleep 1; done'");
    admin.close();

    final stalls = <LinkQuality>[];
    final c = TerminalSessionController(
      transportFactory: () => DartsshTransport(
        connectTimeout: const Duration(seconds: 3),
        healthInterval: const Duration(seconds: 1),
        stallAfter: const Duration(seconds: 2),
        deadAfter: const Duration(seconds: 5),
      ),
      autoReconnect: true,
      policy: const ReconnectPolicy(maxAttempts: 30, unit: Duration(milliseconds: 300)),
      reauth: ({required interactive}) async => auth,
    );
    c.health.addListener(() => stalls.add(c.health.value.quality));
    await c.connect(ep, auth, v(), command: TmuxCommands.attach(name));
    expect(c.phase, TerminalPhase.connected);
    await until(() => c.health.value.quality == LinkQuality.good, within: const Duration(seconds: 5), what: 'first RTT');

    final frozenAt = DateTime.now();
    expect((await Process.run('docker', ['pause', 'pygg-ssh-fixture'])).exitCode, 0);
    await until(() => stalls.contains(LinkQuality.stalled), within: const Duration(seconds: 6), what: 'stall noticed');
    await until(() => c.phase == TerminalPhase.reconnecting, within: const Duration(seconds: 10), what: 'loss noticed');
    final noticed = DateTime.now().difference(frozenAt);
    expect(c.lostReason, contains('No reply'));
    // ignore: avoid_print
    print('loss noticed after ${noticed.inMilliseconds} ms');

    await Future<void>.delayed(const Duration(seconds: 4)); // still frozen: attempts fail and back off
    expect(c.phase, TerminalPhase.reconnecting);

    final thawedAt = DateTime.now();
    expect((await Process.run('docker', ['unpause', 'pygg-ssh-fixture'])).exitCode, 0);
    await until(() => c.phase == TerminalPhase.connected, within: const Duration(seconds: 20), what: 'reattached');
    // ignore: avoid_print
    print('reattached ${DateTime.now().difference(thawedAt).inMilliseconds} ms after the network came back');

    // Same session, program still counting (it never stopped on the host).
    final buf = StringBuffer();
    for (var i = 0; i < c.terminal.buffer.lines.length; i++) {
      buf.writeln(c.terminal.buffer.lines[i].toString());
    }
    final ticks = RegExp(r'tick (\d+)').allMatches(buf.toString()).map((m) => int.parse(m[1]!)).toList();
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(ticks, isNotEmpty);

    final check = DartsshTransport();
    await check.connect(ep, auth, v());
    final ls = await check.exec(TmuxCommands.list);
    expect(ls.stdout, contains(name));
    await check.exec(TmuxCommands.kill(name));
    check.close();
    c.dispose();
    expect(utf8.encode(buf.toString()), isNotEmpty);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));
}
