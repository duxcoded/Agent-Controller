import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/event_log.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/endpoint.dart';
import 'package:pygg_sync/features/ssh/engine/host_key_verifier.dart';
import 'package:pygg_sync/features/ssh/engine/link_health.dart';
import 'package:pygg_sync/features/ssh/engine/sftp.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/terminal_session_controller.dart';
import 'package:pygg_sync/features/ssh/engine/tmux.dart';
import 'package:pygg_sync/features/ssh/terminal/tab_status.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_sessions.dart';

class MemKv implements SecureKv {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

class Pty implements PtyChannel {
  @override
  int? exitCode;
  final out = StreamController<Uint8List>();
  final written = <int>[];
  final _done = Completer<void>();
  @override
  Stream<Uint8List> get output => out.stream;
  @override
  void write(Uint8List data) => written.addAll(data);
  @override
  void resize(int cols, int rows) {}
  @override
  Future<void> get done => _done.future;
  @override
  void close() {
    if (!_done.isCompleted) _done.complete();
    // Like dartssh2: the output ends once the channel's data is done.
    out.close();
  }

  void drop() => close();
}

class Tr implements SshTransport {
  Tr({this.fail});
  final SshError? fail;
  final pty = Pty();
  String? command;
  bool lost = false;
  final h = ValueNotifier(const LinkHealth());
  @override
  Future<void> connect(HostEndpoint endpoint, SshAuth auth, HostKeyVerifier verifier) async {
    if (fail != null) throw fail!;
  }

  @override
  Future<PtyChannel> openPty({required int cols, required int rows, String term = 'xterm-256color', String? command}) async {
    this.command = command;
    return pty;
  }

  @override
  Future<ExecStream> stream(String command) => throw UnimplementedError();
  @override
  Future<ExecResult> exec(String command, {Duration timeout = const Duration(seconds: 15)}) async => const ExecResult(0, '', '');
  @override
  Future<RemoteFs> sftp() => throw UnimplementedError();
  @override
  ValueListenable<LinkHealth> get health => h;
  @override
  void checkNow() {}
  @override
  bool get lostNoReply => lost;
  @override
  Future<void> get done => Future.value();
  @override
  void close() {}
}

final ep = HostEndpoint.parse('vps.example.com', 22);
HostKeyVerifier verifier() => HostKeyVerifier(endpoint: ep, store: KnownHostsStore(MemKv()), prompt: (_, __, ___) async => true);
const fast = ReconnectPolicy(maxAttempts: 3, unit: Duration(milliseconds: 10));

Future<void> until(bool Function() f, {int ms = 2000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!f()) {
    if (DateTime.now().isAfter(end)) fail('condition not met in $ms ms');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

String screen(TerminalSessionController c) => [for (var i = 0; i < c.terminal.buffer.lines.length; i++) c.terminal.buffer.lines[i].toString()].join('\n');

void main() {
  group('HealthMonitor', () {
    test('fast replies → good, with RTT', () async {
      final m = HealthMonitor(ping: () => Future.delayed(const Duration(milliseconds: 20)), onDead: () => fail('dead'), interval: const Duration(seconds: 1));
      m.start();
      await until(() => m.health.value.quality == LinkQuality.good);
      expect(m.health.value.rttMs, inInclusiveRange(15, 200));
      m.dispose();
    });

    test('no reply → stalled, then lost once (onDead)', () async {
      var dead = 0;
      final never = Completer<void>();
      final m = HealthMonitor(ping: () => never.future, onDead: () => dead++, stallAfter: const Duration(seconds: 1), deadAfter: const Duration(seconds: 3));
      m.start();
      await until(() => m.health.value.quality == LinkQuality.stalled, ms: 3000);
      expect(m.health.value.waitingMs, greaterThanOrEqualTo(1000));
      await until(() => dead == 1, ms: 5000);
      expect(m.health.value.quality, LinkQuality.lost);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(dead, 1);
      m.dispose();
    });

    test('back from the background: an old unanswered ping does not count as dead', () async {
      var dead = 0;
      final reply = Completer<void>();
      final m = HealthMonitor(ping: () => reply.future, onDead: () => dead++, stallAfter: const Duration(seconds: 1), deadAfter: const Duration(seconds: 3));
      m.start();
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      m.checkNow(); // as on resume: the wait restarts
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(dead, 0, reason: '4.4 s since the ping, but only 2.2 s since resume');
      reply.complete();
      await until(() => m.health.value.quality != LinkQuality.stalled);
      expect(dead, 0);
      m.dispose();
    });

    test('grading', () {
      expect(LinkHealth.grade(rttMs: 40, jitterMs: 5, stalls: 0), LinkQuality.good);
      expect(LinkHealth.grade(rttMs: 300, jitterMs: 5, stalls: 0), LinkQuality.fair);
      expect(LinkHealth.grade(rttMs: 40, jitterMs: 200, stalls: 0), LinkQuality.fair);
      expect(LinkHealth.grade(rttMs: 40, jitterMs: 5, stalls: 1), LinkQuality.fair);
      expect(LinkHealth.grade(rttMs: 900, jitterMs: 5, stalls: 0), LinkQuality.poor);
      expect(LinkHealth.grade(rttMs: 40, jitterMs: 5, stalls: 2), LinkQuality.poor);
    });
  });

  test('backoff: grows, capped, jittered, bounded', () {
    const p = ReconnectPolicy(maxAttempts: 8);
    final r = Random(1);
    final ds = [for (var i = 0; i < 8; i++) p.delay(i, r)!.inMilliseconds];
    expect(ds.first, inInclusiveRange(800, 1200));
    expect(ds.last, inInclusiveRange(24000, 36000));
    expect(p.delay(8), isNull);
  });

  group('reconnect', () {
    test('tmux tab: drops, reattaches in the same tab; typed input is not replayed', () async {
      final trs = <Tr>[];
      var auths = 0;
      final c = TerminalSessionController(
        transportFactory: () => (trs..add(Tr())).last,
        autoReconnect: true,
        policy: fast,
        reauth: ({required interactive}) async {
          auths++;
          return const PasswordAuth('u', 'p');
        },
      );
      await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: "exec tmux attach-session -t '=web'");
      trs[0].pty.out.add(Uint8List.fromList(utf8.encode('before drop')));
      await Future<void>.delayed(Duration.zero);
      trs[0].lost = true;
      trs[0].pty.drop();
      await until(() => c.phase == TerminalPhase.reconnecting);
      c.terminal.textInput('rm -rf build\r'); // typed while down
      await until(() => c.phase == TerminalPhase.connected);
      expect(trs, hasLength(2));
      expect(trs[1].command, "exec tmux attach-session -t '=web'");
      expect(auths, 1);
      expect(trs[1].pty.written, isEmpty, reason: 'nothing typed while down is sent');
      expect(trs[0].pty.written, isEmpty);
      expect(screen(c), contains('before drop'), reason: 'same tab, scrollback kept');
      expect(screen(c), contains('nothing you typed is resent'));
      c.dispose();
    });

    test('tmux tab: sign-in refused on reconnect → stops (no hammering)', () async {
      final trs = <Tr>[];
      final c = TerminalSessionController(
        transportFactory: () => (trs..add(trs.isEmpty ? Tr() : Tr(fail: const SshError(SshFailure.authRejected)))).last,
        autoReconnect: true,
        policy: fast,
        reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
      );
      await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
      trs[0].pty.drop();
      await until(() => c.phase == TerminalPhase.failed);
      expect(c.error!.kind, SshFailure.authRejected);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(trs, hasLength(2), reason: 'one attempt, then it waits for the user');
      c.dispose();
    });

    test('tmux tab: host key changed on reconnect → failed, no retry', () async {
      final trs = <Tr>[];
      final c = TerminalSessionController(
        transportFactory: () => (trs..add(trs.isEmpty ? Tr() : Tr(fail: const SshError(SshFailure.hostKeyChanged)))).last,
        autoReconnect: true,
        policy: fast,
        reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
      );
      await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
      trs[0].pty.drop();
      await until(() => c.phase == TerminalPhase.failed);
      expect(c.error!.kind, SshFailure.hostKeyChanged);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(trs, hasLength(2), reason: 'no further attempts');
      expect(c.canReconnect, isFalse, reason: 'a changed key needs the Known hosts flow');
      c.dispose();
    });

    test('tmux tab: network stays down → gives up after maxAttempts', () async {
      final trs = <Tr>[];
      final c = TerminalSessionController(
        transportFactory: () => (trs..add(trs.isEmpty ? Tr() : Tr(fail: const SshError(SshFailure.network)))).last,
        autoReconnect: true,
        policy: fast,
        reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
      );
      await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
      trs[0].pty.drop();
      await until(() => c.phase == TerminalPhase.closed, ms: 3000);
      expect(trs, hasLength(1 + 3));
      expect(c.lostReason, contains('Gave up'));
      expect(c.canReconnect, isTrue);
      c.dispose();
    });

    test('tmux tab without a saved password: does not ask by itself', () async {
      final c = TerminalSessionController(
        transportFactory: Tr.new,
        autoReconnect: true,
        policy: fast,
        reauth: ({required interactive}) async => interactive ? const PasswordAuth('u', 'p') : null,
      );
      final first = Tr();
      final c2 = TerminalSessionController(transportFactory: () => first, autoReconnect: true, policy: fast, reauth: ({required interactive}) async => interactive ? const PasswordAuth('u', 'p') : null);
      await c2.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
      first.pty.drop();
      await until(() => c2.phase == TerminalPhase.closed);
      expect(c2.lostReason, contains('needs your password'));
      c.dispose();
      c2.dispose();
    });

    test('plain shell: stays down until the user reconnects, in the same tab', () async {
      final trs = <Tr>[];
      final c = TerminalSessionController(transportFactory: () => (trs..add(Tr())).last, policy: fast, reauth: ({required interactive}) async => const PasswordAuth('u', 'p'));
      await c.connect(ep, const PasswordAuth('u', 'p'), verifier());
      trs[0].pty.drop();
      await until(() => c.phase == TerminalPhase.closed);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(trs, hasLength(1), reason: 'no automatic reconnect for a shell');
      expect(screen(c), contains('Nothing will be resent'));
      await c.reconnectNow();
      expect(c.phase, TerminalPhase.connected);
      expect(trs, hasLength(2));
      expect(trs[1].command, isNull, reason: 'a fresh shell');
      c.dispose();
    });

    test('user close: no banner reason, no reconnect', () async {
      final trs = <Tr>[];
      final c = TerminalSessionController(transportFactory: () => (trs..add(Tr())).last, autoReconnect: true, policy: fast, reauth: ({required interactive}) async => const PasswordAuth('u', 'p'));
      await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
      c.close();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(c.phase, TerminalPhase.closed);
      expect(c.lostReason, isNull);
      expect(trs, hasLength(1));
      c.dispose();
    });
  });

  test('events: connected, lost, reconnecting, reconnected — in that order, no secrets', () async {
    final trs = <Tr>[];
    final ev = <SshEvent>[];
    final c = TerminalSessionController(
      transportFactory: () => (trs..add(Tr())).last,
      autoReconnect: true,
      policy: fast,
      reauth: ({required interactive}) async => const PasswordAuth('u', 'secret-pw'),
    )..onEvent = ev.add;
    await c.connect(ep, const PasswordAuth('u', 'secret-pw'), verifier(), command: "exec tmux attach-session -t '=web'");
    trs[0].lost = true;
    trs[0].pty.drop();
    await until(() => c.phase == TerminalPhase.connected && trs.length == 2);
    final kinds = ev.map((e) => e.kind).toList();
    expect(kinds.first, SshEventKind.connected);
    expect(kinds, containsAllInOrder([SshEventKind.connected, SshEventKind.lost, SshEventKind.reconnecting, SshEventKind.reconnected]));
    expect(ev.map((e) => jsonEncode(e.toJson())).join(), isNot(contains('secret-pw')));
    c.dispose();
  });

  test('back from the background: "Checking connection…" until the next result', () async {
    final tr = Tr();
    final c = TerminalSessionController(transportFactory: () => tr);
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier());
    tr.h.value = const LinkHealth(quality: LinkQuality.good, rttMs: 4);
    expect(tabStatus(c).label, 'Connected · 4 ms');
    c.checkNow();
    expect(c.checking, isTrue);
    expect(tabStatus(c).label, 'Checking connection…', reason: 'the old 4 ms may be stale');
    tr.h.value = const LinkHealth(quality: LinkQuality.good, rttMs: 6);
    expect(c.checking, isFalse);
    expect(tabStatus(c).label, 'Connected · 6 ms');
    c.checkNow();
    tr.h.value = const LinkHealth(quality: LinkQuality.stalled, waitingMs: 9000);
    expect(tabStatus(c).label, 'No reply');
    c.dispose();
  });

  test('manual reconnect is logged as such (no "Reconnected" out of nowhere)', () async {
    final trs = <Tr>[];
    final ev = <SshEvent>[];
    final c = TerminalSessionController(
      transportFactory: () => (trs..add(Tr())).last,
      reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
    )..onEvent = ev.add;
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier());
    trs[0].pty.drop();
    await until(() => c.phase == TerminalPhase.closed);
    await c.reconnectNow();
    final tail = ev.skipWhile((e) => e.kind != SshEventKind.lost).toList();
    expect(tail.map((e) => e.kind), [SshEventKind.lost, SshEventKind.reconnecting, SshEventKind.reconnected]);
    expect(tail[1].detail, 'by you');
    expect(tail[2].detail, 'by you');
    c.dispose();
  });

  test('event tab label round-trips; an oversized one is rejected', () {
    final e = SshEvent(DateTime.fromMillisecondsSinceEpoch(5), SshEventKind.lost, detail: 'x').withTab('tmux web');
    expect(SshEvent.fromJson(jsonDecode(jsonEncode(e.toJson())))!.tab, 'tmux web');
    expect(SshEvent.fromJson({'t': 1, 'k': 'lost', 'tb': 'x' * 65}), isNull);
    expect(SshEvent.fromJson({'t': 1, 'k': 'lost'})!.tab, '', reason: 'older events have no tab');
  });

  test('a network coming up retries a waiting reconnect at once', () async {
    final trs = <Tr>[];
    const slow = ReconnectPolicy(maxAttempts: 5, unit: Duration(seconds: 30));
    final net = StreamController<Object?>();
    final sessions = SshSessions(watchLifecycle: false, networkEvents: net.stream);
    final c = TerminalSessionController(
      transportFactory: () => (trs..add(Tr())).last,
      autoReconnect: true,
      policy: slow,
      reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
    );
    sessions.add(title: 'x', endpoint: ep, controller: c, hostId: 'h', tmuxSession: 'web');
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
    trs[0].pty.drop();
    await until(() => c.phase == TerminalPhase.reconnecting && c.nextRetryAt != null);
    expect(c.nextRetryAt!.difference(DateTime.now()).inSeconds, greaterThan(5), reason: 'long backoff');
    net.add('available');
    await until(() => c.phase == TerminalPhase.connected);
    expect(trs, hasLength(2));
    sessions.dispose();
    await net.close();
  });

  test('"checking" ends on a drop and never sticks', () async {
    final trs = <Tr>[];
    final c = TerminalSessionController(transportFactory: () => (trs..add(Tr())).last);
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier());
    c.checkNow();
    expect(c.checking, isTrue);
    trs[0].pty.drop();
    await until(() => c.phase == TerminalPhase.closed);
    expect(c.checking, isFalse);
    c.dispose();
  });

  test('tmux detach or session end (exit status) does not auto-reattach', () async {
    final trs = <Tr>[];
    final ev = <SshEvent>[];
    final c = TerminalSessionController(
      transportFactory: () => (trs..add(Tr())).last,
      autoReconnect: true,
      policy: fast,
      reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
    )..onEvent = ev.add;
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: "exec tmux attach-session -t '=web'");
    trs[0].pty.exitCode = 0; // tmux exited by itself
    trs[0].pty.drop();
    await until(() => c.phase == TerminalPhase.closed);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(trs, hasLength(1), reason: 'no reattach loop');
    expect(c.lostReason, contains('Detached from tmux'));
    expect(tabStatus(c).label, 'Detached', reason: 'not "Connection lost"');
    expect(c.canReconnect, isTrue, reason: 'the user can still attach again');
    expect(ev.map((e) => e.kind), isNot(contains(SshEventKind.lost)));
    c.dispose();
  });

  test('shell exit is reported as such, not as a lost connection', () async {
    final tr = Tr();
    final c = TerminalSessionController(transportFactory: () => tr);
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier());
    tr.pty.exitCode = 3;
    tr.pty.drop();
    await until(() => c.phase == TerminalPhase.closed);
    expect(c.lostReason, 'The shell ended (exit 3).');
    expect(tabStatus(c).label, 'Shell ended');
    c.dispose();
  });

  test('no exit status (link dropped) still reattaches a tmux tab', () async {
    final trs = <Tr>[];
    final c = TerminalSessionController(
      transportFactory: () => (trs..add(Tr())).last,
      autoReconnect: true,
      policy: fast,
      reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
    );
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
    trs[0].pty.drop();
    await until(() => c.phase == TerminalPhase.connected && trs.length == 2);
    c.dispose();
  });

  test('tmux session gone (exit 75): said plainly, never reattached, no Attach again', () async {
    final trs = <Tr>[];
    final ev = <SshEvent>[];
    final c = TerminalSessionController(
      transportFactory: () => (trs..add(Tr())).last,
      autoReconnect: true,
      policy: fast,
      reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
    )..onEvent = ev.add;
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
    trs[0].pty.exitCode = TmuxCommands.goneExit;
    trs[0].pty.drop();
    await until(() => c.phase == TerminalPhase.closed);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(trs, hasLength(1));
    expect(c.tmuxGone, isTrue);
    expect(tabStatus(c).label, 'Session ended');
    expect(ev.last.detail, 'tmux session gone');
    c.dispose();
  });

  test('tmux check failed (exit 76): unknown, so it tries again and forgets nothing', () async {
    final trs = <Tr>[];
    final ev = <SshEvent>[];
    final c = TerminalSessionController(
      transportFactory: () => (trs..add(Tr())).last,
      autoReconnect: true,
      policy: fast,
      reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
    )..onEvent = ev.add;
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
    trs[0].pty.exitCode = TmuxCommands.checkFailedExit;
    trs[0].pty.drop();
    await until(() => c.phase == TerminalPhase.connected && trs.length == 2);
    expect(c.tmuxGone, isFalse);
    expect(c.endedOnHost, isFalse);
    expect(ev.map((e) => e.detail), contains('tmux check failed'));
    expect(ev.map((e) => e.detail), isNot(contains('tmux session gone')));
    c.dispose();
  });

  test('tmux check failing every time (exit 76) gives up after 3, not forever', () async {
    final trs = <Tr>[];
    final ev = <SshEvent>[];
    final c = TerminalSessionController(
      transportFactory: () => (trs..add(Tr())).last,
      autoReconnect: true,
      policy: fast,
      reauth: ({required interactive}) async => const PasswordAuth('u', 'p'),
    )..onEvent = ev.add;
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier(), command: 'x');
    for (var i = 0; i < 3; i++) {
      await until(() => c.phase == TerminalPhase.connected && trs.length == i + 1);
      trs[i].pty.exitCode = TmuxCommands.checkFailedExit;
      trs[i].pty.drop();
    }
    await until(() => c.phase == TerminalPhase.closed);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(trs, hasLength(3));
    expect(c.tmuxGone, isFalse);
    expect(ev.last.kind, SshEventKind.gaveUp);
    expect(c.canReconnect, isTrue);
    c.dispose();
  });

  group('EventLog', () {
    test('newest first, capped, survives a round trip', () async {
      final log = EventLog(MemKv(), 3);
      for (var i = 0; i < 5; i++) {
        await log.add('h1', SshEvent(DateTime.fromMillisecondsSinceEpoch(1000 * i), SshEventKind.stalled, ms: i));
      }
      final r = await log.read('h1');
      expect(r.map((e) => e.ms), [4, 3, 2]);
      expect(await log.read('h2'), isEmpty, reason: 'per host');
    });

    test('concurrent adds are not lost', () async {
      final log = EventLog(MemKv());
      await Future.wait([for (var i = 0; i < 20; i++) log.add('h', SshEvent(DateTime.now(), SshEventKind.connected, ms: i))]);
      expect(await log.read('h'), hasLength(20));
    });

    test('damaged or odd data is skipped, not trusted', () async {
      final kv = MemKv();
      final log = EventLog(kv);
      kv.m['pygg_ssh_events_v1_h'] = 'not json';
      expect(await log.read('h'), isEmpty);
      kv.m['pygg_ssh_events_v1_h'] = jsonEncode([
        {'t': 1, 'k': 'connected'},
        {'t': 'x', 'k': 'connected'},
        {'t': 1, 'k': 'nope'},
        {'t': 1, 'k': 'failed', 'd': 'x' * 500},
      ]);
      expect(await log.read('h'), hasLength(1));
      await log.clear('h');
      expect(kv.m.containsKey('pygg_ssh_events_v1_h'), isFalse);
    });
  });
}
