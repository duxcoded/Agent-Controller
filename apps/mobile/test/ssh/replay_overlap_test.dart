import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/hosts/log_viewer_page.dart';

void main() {
  test('finds where the replay catches up (unique multi-line match)', () {
    final had = ['a', 'b', 'c', 'd', 'e', 'f'];
    final held = ['b', 'c', 'd', 'e', 'f', 'g', 'h'];
    expect(replayOverlap(had, held), 4, reason: 'skip b..f, keep g, h');
  });

  test('new lines repeating the last one are kept (lastIndexOf dropped them)', () {
    final had = ['10:00 a', '10:01 b', 'ping', 'ping', 'ping'];
    final held = ['10:00 a', '10:01 b', 'ping', 'ping', 'ping', 'ping', 'ping'];
    expect(replayOverlap(had, held), 4);
  });

  test('a short overlap is not proof (could be new lines that look the same)', () {
    // Codex: had [a, b], held [b, new] must not drop "b".
    expect(replayOverlap(['a', 'b'], ['b', 'new']), -1);
    expect(replayOverlap(['a', 'b', 'c', 'd', 'e', 'f'], ['c', 'd', 'e', 'f', 'g']), -1, reason: 'only 4 of the last 5 overlap');
  });

  test('ambiguous → -1 (keep everything)', () {
    expect(replayOverlap(['x', 'x'], ['x', 'x', 'x', 'x']), -1);
  });

  test('no match (log rotated) or nothing had → -1', () {
    expect(replayOverlap(['a', 'b'], ['c', 'd']), -1);
    expect(replayOverlap([], ['c']), -1);
    expect(replayOverlap(['a'], []), -1);
  });

  test('history shorter than the context still matches in full', () {
    expect(replayOverlap(['only'], ['only', 'next']), 0);
  });
}
