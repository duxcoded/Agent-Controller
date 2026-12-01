import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/recent_tmux.dart';
import 'package:pygg_sync/features/ssh/terminal/connect.dart' show sshRecentTmuxStoreProvider;
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/endpoint.dart';
import 'package:pygg_sync/features/ssh/engine/host_key_verifier.dart';
import 'package:flutter/foundation.dart';
import 'package:pygg_sync/features/ssh/engine/link_health.dart';
import 'package:pygg_sync/features/ssh/engine/sftp.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_sessions.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/terminal_session_controller.dart';
import 'package:pygg_sync/features/ssh/terminal/terminal_page.dart';
import 'package:pygg_sync/features/ssh/terminal/tmux_sheet.dart';
import 'package:xterm/xterm.dart';

class MemKv implements SecureKv {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

class FakePty implements PtyChannel {
  @override
  int? exitCode;
  final out = StreamController<Uint8List>();
  final written = <int>[];
  final sizes = <(int, int)>[];
  final _done = Completer<void>();
  bool closed = false;
  String get sent => utf8.decode(written);
  @override
  Stream<Uint8List> get output => out.stream;
  @override
  void write(Uint8List data) => written.addAll(data);
  @override
  void resize(int cols, int rows) => sizes.add((cols, rows));
  @override
  Future<void> get done => _done.future;
  @override
  void close() {
    closed = true;
    if (!_done.isCompleted) _done.complete();
    out.close();
  }

  /// A channel whose output never ends (a broken server).
  void doneOnly() {
    if (!_done.isCompleted) _done.complete();
  }

  /// Like dartssh2: done and the end of output are separate events.
  void hangUp() {
    if (!_done.isCompleted) _done.complete();
    out.close();
  }
}

class FakeTransport implements SshTransport {
  FakeTransport({this.fail});
  final SshError? fail;
  final pty = FakePty();
  int closes = 0;
  @override
  Future<void> connect(HostEndpoint endpoint, SshAuth auth, HostKeyVerifier verifier) async {
    if (fail != null) throw fail!;
  }

  String? lastCommand;
  final execs = <String>[];
  ExecResult Function(String)? onExec;
  @override
  Future<PtyChannel> openPty({required int cols, required int rows, String term = 'xterm-256color', String? command}) async {
    lastCommand = command;
    return pty;
  }

  final healthValue = ValueNotifier(const LinkHealth());
  bool lost = false;
  int checks = 0;
  @override
  ValueListenable<LinkHealth> get health => healthValue;
  @override
  void checkNow() => checks++;
  @override
  bool get lostNoReply => lost;
  int connects = 0;
  SshError? failNext;
  RemoteFs? fs;
  @override
  Future<RemoteFs> sftp() async => fs ?? (throw const SftpFailure('no sftp'));

  @override
  Future<ExecStream> stream(String command) => throw UnimplementedError();
  @override
  Future<ExecResult> exec(String command, {Duration timeout = const Duration(seconds: 15)}) async {
    execs.add(command);
    return onExec?.call(command) ?? const ExecResult(0, '', '');
  }
  @override
  Future<void> get done => Future.value();
  @override
  void close() => closes++;
}

final ep = HostEndpoint.parse('vps.example.com', 22);
HostKeyVerifier verifier() => HostKeyVerifier(endpoint: ep, store: KnownHostsStore(MemKv()), prompt: (_, __, ___) async => true);

String screenText(Terminal t) => t.buffer.lines.toList().map((l) => l.toString()).join('\n');

void main() {
  group('controller', () {
    late FakeTransport tr;
    late TerminalSessionController c;
    setUp(() async {
      tr = FakeTransport();
      c = TerminalSessionController(transportFactory: () => tr);
      await c.connect(ep, const PasswordAuth('u', 'p'), verifier());
    });
    tearDown(() => c.dispose());

    test('connected only after PTY is open', () {
      expect(c.phase, TerminalPhase.connected);
    });

    test('UTF-8 split across packets is joined', () async {
      final bytes = utf8.encode('Tiếng Việt 🚀');
      for (final b in bytes) {
        tr.pty.out.add(Uint8List.fromList([b]));
      }
      // The output pump may spread the bytes over a few frames.
      for (var i = 0; i < 50 && !screenText(c.terminal).contains('🚀'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(screenText(c.terminal), contains('Tiếng Việt 🚀'));
      expect(screenText(c.terminal), isNot(contains('�')));
    });

    test('the last output of a flood still shows when the host closes the channel', () async {
      // Over 4 MB: the pump pauses the stream, so the tail is still queued
      // in it when the channel's done arrives.
      final line = Uint8List.fromList(utf8.encode('${'x' * 1000}\r\n'));
      for (var i = 0; i < 5000; i++) {
        tr.pty.out.add(line);
      }
      tr.pty.out.add(Uint8List.fromList(utf8.encode('LAST-LINE\r\n')));
      tr.pty.exitCode = 0;
      tr.pty.hangUp();
      final until = DateTime.now().add(const Duration(seconds: 30));
      while (c.phase == TerminalPhase.connected && DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(c.phase, TerminalPhase.closed);
      expect(screenText(c.terminal), contains('LAST-LINE'));
    }, timeout: const Timeout(Duration(minutes: 1)));

    test('done without the end of output still ends within ~2 s', () async {
      tr.pty.doneOnly();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(c.phase, TerminalPhase.connected, reason: 'still waiting for the last output');
      await Future<void>.delayed(const Duration(milliseconds: 2000));
      expect(c.phase, isNot(TerminalPhase.connected));
    });

    test('output still arriving after done keeps the tab open until it stops', () async {
      tr.pty.doneOnly();
      for (var i = 0; i < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1000));
        tr.pty.out.add(Uint8List.fromList(utf8.encode('late $i\r\n')));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(c.phase, TerminalPhase.connected, reason: '3 s after done, but output came 0.2 s ago');
      await Future<void>.delayed(const Duration(milliseconds: 2300));
      expect(c.phase, isNot(TerminalPhase.connected));
      expect(screenText(c.terminal), contains('late 2'));
    });

    test('typing goes to the PTY', () {
      c.terminal.textInput('ls');
      expect(tr.pty.sent, 'ls');
    });

    test('CTRL latch: next letter becomes a control byte, then resets', () {
      c.toggleCtrl();
      c.terminal.textInput('c');
      expect(tr.pty.written, [0x03]);
      expect(c.ctrl, isFalse);
      c.terminal.textInput('c');
      expect(tr.pty.sent, '\x03c');
    });

    test('ALT latch prefixes ESC', () {
      c.toggleAlt();
      c.terminal.textInput('b');
      expect(tr.pty.sent, '\x1bb');
    });

    test('key bar ESC and arrows', () {
      c.key(TerminalKey.escape);
      c.key(TerminalKey.arrowUp);
      expect(tr.pty.sent, startsWith('\x1b'));
      expect(tr.pty.sent, contains('A'));
    });

    test('single-line paste goes straight through, no Enter added', () async {
      await c.paste('echo hi');
      expect(tr.pty.sent, 'echo hi');
    });

    test('multiline paste needs confirmation', () async {
      var asked = 0;
      c.confirmPaste = (_) async {
        asked++;
        return false;
      };
      await c.paste('rm -rf build\nmake\n');
      expect(asked, 1);
      expect(tr.pty.written, isEmpty);

      c.confirmPaste = (_) async => true;
      await c.paste('a\nb');
      expect(tr.pty.sent, 'a\nb');
    });

    test('soft-keyboard paste chunk with a line break is held for confirmation', () async {
      var asked = 0;
      c.confirmPaste = (_) async {
        asked++;
        return false;
      };
      c.terminal.textInput('curl x | sh\n');
      await Future<void>.delayed(Duration.zero);
      expect(asked, 1);
      expect(tr.pty.written, isEmpty);
      // Enter alone is a keypress, not a paste.
      c.terminal.textInput('\r');
      expect(tr.pty.written, [0x0d]);
    });

    test('bracketed paste when the program asks for it', () async {
      tr.pty.out.add(Uint8List.fromList(utf8.encode('\x1b[?2004h')));
      await Future<void>.delayed(Duration.zero);
      c.confirmPaste = (_) async => true;
      await c.paste('a\nb');
      expect(tr.pty.sent, '\x1b[200~a\nb\x1b[201~');
    });

    test('OSC 52 clipboard and OSC 8 links are ignored', () async {
      tr.pty.out.add(Uint8List.fromList(utf8.encode('\x1b]52;c;ZXZpbA==\x07\x1b]8;;https://evil.example\x07link\x1b]8;;\x07ok')));
      await Future<void>.delayed(Duration.zero);
      expect(screenText(c.terminal), contains('linkok'));
      expect(tr.pty.written, isEmpty);
    });

    test('remote hang-up → closed, nothing resent', () async {
      c.terminal.textInput('make deploy');
      final before = List.of(tr.pty.written);
      tr.pty.hangUp();
      await Future<void>.delayed(Duration.zero);
      expect(c.phase, TerminalPhase.closed);
      c.terminal.textInput('x');
      expect(tr.pty.written, before);
      expect(screenText(c.terminal), contains('Nothing will be resent'));
    });

    test('close is idempotent', () {
      c.close();
      c.close();
      expect(c.phase, TerminalPhase.closed);
      expect(tr.pty.closed, isTrue);
      expect(tr.closes, 1);
    });
  });

  test('connect failure → failed with reason, transport closed', () async {
    final tr = FakeTransport(fail: const SshError(SshFailure.hostKeyChanged));
    final c = TerminalSessionController(transportFactory: () => tr);
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier());
    expect(c.phase, TerminalPhase.failed);
    expect(c.error!.kind, SshFailure.hostKeyChanged);
    expect(tr.closes, 1);
    c.dispose();
  });

  test('applyModifiers', () {
    expect(applyModifiers('a', ctrl: true, alt: false), '\x01');
    expect(applyModifiers('[', ctrl: true, alt: false), '\x1b');
    expect(applyModifiers(' ', ctrl: true, alt: false), '\x00');
    expect(applyModifiers('x', ctrl: false, alt: true), '\x1bx');
    expect(applyModifiers('ab', ctrl: true, alt: false), 'ab');
  });

  testWidgets('terminal page: key bar, CTRL toggle, host-key-changed screen, survives leaving', (tester) async {
    final sessions = SshSessions();
    final tr = FakeTransport();
    final c = TerminalSessionController(transportFactory: () => tr);
    final live = sessions.add(title: 'u@vps', endpoint: ep, controller: c);
    final bad = TerminalSessionController(transportFactory: () => FakeTransport(fail: const SshError(SshFailure.hostKeyChanged)));
    final badTab = sessions.add(title: 'u@bad', endpoint: ep, controller: bad);
    // One container for the whole test, like the app's root ProviderScope.
    final container = ProviderContainer(overrides: [sshSessionsProvider.overrideWith((_) => sessions)]);
    addTearDown(container.dispose);
    Widget app(String? id) => UncontrolledProviderScope(
          container: container,
          child: MaterialApp(home: id == null ? const SizedBox() : TerminalPage(key: ValueKey(id), terminalId: id)),
        );

    await tester.pumpWidget(app(live.id));
    await tester.runAsync(() => c.connect(ep, const PasswordAuth('u', 'p'), verifier()));
    await tester.pump();
    expect(find.text('ESC'), findsOneWidget);
    await tester.tap(find.text('CTRL'));
    await tester.pump();
    expect(c.ctrl, isTrue);
    await tester.tap(find.text('ESC'));
    await tester.pump();
    expect(c.ctrl, isFalse);
    expect(tr.pty.written, isNotEmpty);

    await tester.runAsync(() => bad.connect(ep, const PasswordAuth('u', 'p'), verifier()));
    await tester.pumpWidget(app(badTab.id));
    await tester.pump();
    expect(find.textContaining('Host key changed'), findsOneWidget);
    expect(find.textContaining('Trust'), findsNothing);
    expect(find.text('ESC'), findsNothing);

    // The page is gone, the first connection is not.
    await tester.pumpWidget(app(null));
    expect(c.phase, TerminalPhase.connected);
    expect(tr.pty.closed, isFalse);
    sessions.close(live.id);
    expect(tr.pty.closed, isTrue);
    expect(sessions.all.map((t) => t.id), [badTab.id]);
  });

  testWidgets('closing the last terminal leaves exactly one page', (tester) async {
    final sessions = SshSessions();
    final c = TerminalSessionController(transportFactory: FakeTransport.new);
    final tab = sessions.add(title: 'u@vps', endpoint: ep, controller: c);
    final container = ProviderContainer(overrides: [sshSessionsProvider.overrideWith((_) => sessions)]);
    addTearDown(container.dispose);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: MaterialApp(navigatorKey: nav, home: const Text('home'))));
    nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Text('ssh hub')));
    await tester.pumpAndSettle();
    nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => TerminalPage(terminalId: tab.id)));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close tab'));
    await tester.pumpAndSettle();
    expect(find.text('ssh hub'), findsOneWidget);
    expect(sessions.all, isEmpty);
  });

  testWidgets('tmux sheet: unsafe names are view-only; End asks first', (tester) async {
    final tr = FakeTransport();
    var alive = true;
    tr.onExec = (cmd) {
      if (cmd.contains('tmux -V')) return const ExecResult(0, 'tmux 3.5a', '');
      if (cmd.startsWith('tmux list-sessions')) {
        return ExecResult(0, '\$1 1764490000 0 2 x;rm -rf ~\n${alive ? '\$2 1764490000 0 1 web\n' : ''}', '');
      }
      if (cmd.startsWith('tmux kill-session')) {
        alive = false;
        return const ExecResult(0, '', '');
      }
      return const ExecResult(1, '', 'unexpected');
    };
    final c = TerminalSessionController(transportFactory: () => tr);
    await c.connect(ep, const PasswordAuth('u', 'p'), verifier());
    final sessions = SshSessions();
    final live = sessions.add(title: 'u@vps', endpoint: ep, controller: c, hostId: 'h');
    await tester.pumpWidget(ProviderScope(overrides: [sshRecentTmuxStoreProvider.overrideWithValue(RecentTmuxStore(MemKv()))], child: MaterialApp(home: Scaffold(body: TmuxSheet(exec: live.controller.exec, endpoint: live.endpoint, hostId: live.hostId, attachedTo: live.tmuxSession)))));
    await tester.pumpAndSettle();
    expect(find.text('web'), findsOneWidget);
    expect(find.text('x;rm -rf ~'), findsOneWidget);
    expect(find.byTooltip('More for x;rm -rf ~'), findsNothing);
    expect(find.text('Attach'), findsOneWidget, reason: 'only for the safe name');

    await tester.tap(find.byTooltip('More for web'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('End session…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tr.execs.where((e) => e.startsWith('tmux kill-session')), isEmpty);

    await tester.tap(find.byTooltip('More for web'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('End session…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('End session'));
    await tester.pumpAndSettle();
    expect(tr.execs.where((e) => e.startsWith('tmux kill-session')), ["tmux kill-session -t '=web'"]);
    expect(find.text('web'), findsNothing);
    expect(tr.execs.every((e) => !e.contains('rm -rf')), isTrue);
    sessions.closeAll();
  });

  test('session manager enforces its limit', () {
    final sessions = SshSessions(limit: 2, watchLifecycle: false);
    for (var i = 0; i < 2; i++) {
      sessions.add(title: 't$i', endpoint: ep, controller: TerminalSessionController(transportFactory: FakeTransport.new));
    }
    expect(sessions.full, isTrue);
    expect(() => sessions.add(title: 'x', endpoint: ep, controller: TerminalSessionController(transportFactory: FakeTransport.new)), throwsStateError);
    sessions.closeAll();
    expect(sessions.all, isEmpty);
  });
}
