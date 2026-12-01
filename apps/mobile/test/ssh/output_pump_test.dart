import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/engine/terminal_session_controller.dart';

/// A sink as slow as xterm under a flood: [ms] of work per write.
void Function(List<int>) slow(List<int> got, int ms) => (b) {
      final sw = Stopwatch()..start();
      while (sw.elapsedMilliseconds < ms) {}
      got.addAll(b);
    };

Future<void> drain(OutputPump p) async {
  while (p.pending > 0) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  test('interactive output goes straight through (no added latency)', () {
    final got = <int>[];
    OutputPump(got.addAll).add([1, 2, 3]);
    expect(got, [1, 2, 3]);
  });

  test('a flood is held to the time budget, then finishes in order', () async {
    final got = <int>[];
    final p = OutputPump(slow(got, 3));
    for (var i = 0; i < 20; i++) {
      p.add([i]);
    }
    expect(got.length, lessThan(6), reason: 'only ~8 ms of work ran before yielding to the UI');
    await drain(p);
    expect(got, List.generate(20, (i) => i));
  });

  test('backpressure: pauses the source above high, resumes below low', () async {
    final ctl = StreamController<List<int>>();
    final got = <int>[];
    final p = OutputPump(slow(got, 3), high: 50, low: 20);
    final sub = ctl.stream.listen(p.add);
    p.source = sub;
    for (var i = 0; i < 10; i++) {
      p.add(List.filled(10, i));
    }
    expect(sub.isPaused, isTrue);
    await drain(p);
    expect(sub.isPaused, isFalse);
    expect(got, hasLength(100));
    await sub.cancel();
    await ctl.close();
  });

  test('flush writes everything now; close drops the rest', () {
    final got = <int>[];
    final p = OutputPump(slow(got, 5));
    p.add([1]);
    p.add([2]); // over budget: queued
    p.add([3]);
    expect(got.length, lessThan(3));
    p.flush();
    expect(got, [1, 2, 3]);
    p.close();
    p.add([9]);
    expect(got, [1, 2, 3]);
  });
}
