import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/domain/log_source.dart';
import 'package:pygg_sync/features/ssh/engine/link_health.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_transport.dart';
import 'package:pygg_sync/features/ssh/hosts/log_viewer_page.dart';

class FakeStream implements ExecStream {
  final out = StreamController<Uint8List>();
  final err = StreamController<Uint8List>();
  final code = Completer<int?>();
  bool closed = false;
  void line(String s) => out.add(Uint8List.fromList(utf8.encode('$s\n')));
  @override
  Stream<Uint8List> get stdout => out.stream;
  @override
  Stream<Uint8List> get stderr => err.stream;
  @override
  Future<int?> get exitCode => code.future;
  @override
  void close() {
    closed = true;
    if (!code.isCompleted) code.complete(null);
  }
}

void main() {
  const src = LogSource(id: 'a', kind: LogKind.file, target: '/var/log/app.log');

  Future<(FakeStream, List<String>)> pump(WidgetTester t, {int maxLines = 5000, VoidCallback? onDispose, LogResume? resume, List<FakeStream>? all, ValueListenable<LinkHealth>? link}) async {
    final s = FakeStream();
    final cmds = <String>[];
    all?.add(s);
    await t.pumpWidget(MaterialApp(
      home: LogViewerPage(
        source: src,
        hostTitle: 'vps',
        maxLines: maxLines,
        onDispose: onDispose,
        resume: resume,
        link: link,
        open: (c) async {
          cmds.add(c);
          if (all != null && cmds.length > 1) {
            all.add(FakeStream());
            return all.last;
          }
          return s;
        },
      ),
    ));
    await t.pump();
    return (s, cmds);
  }

  testWidgets('runs the source command and shows lines in batches', (t) async {
    final (s, cmds) = await pump(t);
    expect(cmds, [src.command()]);
    expect(find.text('Waiting for lines…'), findsOneWidget);
    s.line('hello');
    s.line('ERROR boom');
    await t.pump(const Duration(milliseconds: 200));
    expect(find.text('hello'), findsOneWidget);
    expect(find.text('ERROR boom'), findsOneWidget);
    expect(find.textContaining('2 lines'), findsOneWidget);
    s.close();
    await t.pumpAndSettle();
  });

  testWidgets('filter and errors-only', (t) async {
    final (s, _) = await pump(t);
    for (final l in ['GET /a 200', 'WARN slow', 'ERROR db down', 'GET /b 200']) {
      s.line(l);
    }
    await t.pump(const Duration(milliseconds: 200));
    await t.tap(find.byTooltip('More'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(CheckedPopupMenuItem<String>, 'Errors only'));
    await t.pumpAndSettle();
    expect(find.text('ERROR db down'), findsOneWidget);
    expect(find.text('GET /a 200'), findsNothing);
    await t.tap(find.byTooltip('More'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(CheckedPopupMenuItem<String>, 'Errors only'));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip('Filter lines'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '/b');
    await t.pump();
    expect(find.text('GET /b 200'), findsOneWidget);
    expect(find.text('GET /a 200'), findsNothing);
    s.close();
    await t.pumpAndSettle();
  });

  testWidgets('bounded buffer drops the oldest lines and says so', (t) async {
    final (s, _) = await pump(t, maxLines: 10);
    for (var i = 0; i < 25; i++) {
      s.line('line $i');
    }
    await t.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('Oldest 15 lines dropped'), findsOneWidget);
    expect(find.textContaining('10 lines'), findsWidgets);
    s.close();
    await t.pumpAndSettle();
  });

  testWidgets('end of command is shown with a Restart; leaving closes the stream', (t) async {
    var disposed = 0;
    final (s, _) = await pump(t, onDispose: () => disposed++);
    s.code.complete(1);
    await t.pumpAndSettle();
    expect(find.textContaining('exit code 1'), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Try again'), findsOneWidget);
    await t.pumpWidget(const MaterialApp(home: SizedBox()));
    expect(s.closed, isTrue);
    expect(disposed, 1);
  });

  testWidgets('Pause freezes the display; new lines are held and counted', (t) async {
    final (s, _) = await pump(t);
    s.line('one');
    await t.pump(const Duration(milliseconds: 200));
    await t.tap(find.byTooltip('Pause display'));
    await t.pump();
    s.line('two');
    s.line('three');
    await t.pump(const Duration(milliseconds: 200));
    expect(find.text('two'), findsNothing, reason: 'display is frozen');
    expect(find.textContaining('Display paused · 2 new lines'), findsOneWidget);
    await t.tap(find.text('Resume · 2 new'));
    await t.pump(const Duration(milliseconds: 200));
    expect(find.text('three'), findsOneWidget);
    s.close();
    await t.pumpAndSettle();
  });

  testWidgets('connection lost (no exit status) ≠ command exited; resumes when the tab is back', (t) async {
    final up = ValueNotifier(true);
    final all = <FakeStream>[];
    final (s, cmds) = await pump(t, resume: LogResume(up: up), all: all);
    s.line('before');
    await t.pump(const Duration(milliseconds: 200));
    up.value = false;
    s.code.complete(null); // channel gone
    await t.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('Connection lost'), findsOneWidget);
    expect(find.textContaining('resumes when the terminal reconnects'), findsOneWidget);
    expect(cmds, hasLength(1), reason: 'waits for the tab, no hammering');
    up.value = true;
    await t.pump(const Duration(milliseconds: 400));
    expect(cmds, hasLength(2));
    // The command replays its recent lines: those we had are not repeated.
    all.last.line('before');
    all.last.line('after');
    await t.pump(const Duration(milliseconds: 1700));
    await t.pump(const Duration(milliseconds: 200));
    expect(find.text('— Connection restored —'), findsOneWidget);
    expect(find.text('before'), findsOneWidget, reason: 'kept once, not replayed');
    expect(find.text('after'), findsOneWidget);
    all.last.close();
    await t.pumpAndSettle();
  });

  testWidgets('own connection: lost → "Reconnect and resume" only on request', (t) async {
    var asked = 0;
    final all = <FakeStream>[];
    final (s, cmds) = await pump(t, resume: LogResume(reconnect: () async {
      asked++;
      return true;
    }), all: all);
    s.code.complete(null);
    await t.pump(const Duration(milliseconds: 500));
    expect(asked, 0);
    await t.tap(find.text('Reconnect and resume'));
    await t.pump(const Duration(milliseconds: 200));
    expect(asked, 1);
    expect(cmds, hasLength(2));
    all.last.close();
    await t.pumpAndSettle();
  });

  testWidgets('no match → Clear filters', (t) async {
    final (s, _) = await pump(t);
    s.line('hello');
    await t.pump(const Duration(milliseconds: 200));
    await t.tap(find.byTooltip('Filter lines'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'zzz');
    await t.pump();
    expect(find.text('No lines match.'), findsOneWidget);
    await t.tap(find.text('Clear filters'));
    await t.pump();
    expect(find.text('hello'), findsOneWidget);
    s.close();
    await t.pumpAndSettle();
  });

  testWidgets('a stalled link shows on the viewer (the log just goes quiet otherwise)', (t) async {
    final link = ValueNotifier(const LinkHealth(quality: LinkQuality.good, rttMs: 5));
    final (s, _) = await pump(t, link: link);
    expect(find.textContaining('· live ·'), findsOneWidget);
    link.value = const LinkHealth(quality: LinkQuality.stalled, waitingMs: 12000);
    await t.pump();
    expect(find.textContaining('· no reply ·'), findsOneWidget);
    expect(find.textContaining('No reply for 12 s'), findsOneWidget);
    link.value = const LinkHealth(quality: LinkQuality.good, rttMs: 5);
    await t.pump();
    expect(find.textContaining('No reply'), findsNothing);
    s.close();
    await t.pumpAndSettle();
  });

  testWidgets('Wrap lines off: one row per line, scrolled sideways', (t) async {
    final (s, _) = await pump(t);
    final long = 'x' * 400;
    s.line(long);
    await t.pump(const Duration(milliseconds: 200));
    expect(t.widget<Text>(find.text(long)).softWrap, isTrue);
    await t.tap(find.byTooltip('More'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(CheckedPopupMenuItem<String>, 'Wrap lines'));
    await t.pumpAndSettle();
    expect(t.widget<Text>(find.text(long)).softWrap, isFalse);
    expect(find.byWidgetPredicate((w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal), findsOneWidget);
    s.close();
    await t.pumpAndSettle();
  });

  testWidgets('lines held while paused count as already seen after a drop', (t) async {
    final up = ValueNotifier(true);
    final all = <FakeStream>[];
    final (s, cmds) = await pump(t, resume: LogResume(up: up), all: all);
    s.line('one');
    await t.pump(const Duration(milliseconds: 200));
    await t.tap(find.byTooltip('Pause display'));
    await t.pump();
    s.line('two'); // held, not drawn
    await t.pump(const Duration(milliseconds: 200));
    up.value = false;
    s.code.complete(null);
    await t.pump(const Duration(milliseconds: 200));
    up.value = true;
    await t.pump(const Duration(milliseconds: 400));
    all.last.line('one');
    all.last.line('two');
    all.last.line('three');
    await t.pump(const Duration(milliseconds: 1700));
    await t.tap(find.textContaining('Resume'));
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('two'), findsOneWidget, reason: 'not repeated');
    expect(find.text('three'), findsOneWidget);
    expect(find.text('— Connection restored —'), findsOneWidget);
    all.last.close();
    await t.pumpAndSettle();
  });

  testWidgets('a stream that ends inside the replay window keeps its lines', (t) async {
    final up = ValueNotifier(true);
    final all = <FakeStream>[];
    final (s, _) = await pump(t, resume: LogResume(up: up), all: all);
    s.line('a');
    await t.pump(const Duration(milliseconds: 200));
    up.value = false;
    s.code.complete(null);
    await t.pump(const Duration(milliseconds: 200));
    up.value = true;
    await t.pump(const Duration(milliseconds: 400));
    all.last.line('a');
    all.last.line('b');
    await t.pump(const Duration(milliseconds: 100));
    all.last.code.complete(0); // exits before 1.5 s
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('b'), findsOneWidget);
    await t.pumpAndSettle();
  });
}
