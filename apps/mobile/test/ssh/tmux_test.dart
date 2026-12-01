import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/tmux.dart';

void main() {
  group('names', () {
    test('only [A-Za-z0-9_-]{1,32}', () {
      for (final ok in ['web', 'pygg-ab12', 'A_b-9', 'x' * 32]) {
        expect(TmuxName.valid(ok), isTrue, reason: ok);
      }
      for (final bad in ['', 'x' * 33, 'a b', "a'b", 'a;rm -rf ~', r'$(id)', '`id`', 'a\nb', 'a:b', 'a.b', '=a', 'ă', 'a|b']) {
        expect(TmuxName.valid(bad), isFalse, reason: bad);
      }
    });

    test('suggestions are valid', () {
      for (var i = 0; i < 50; i++) {
        expect(TmuxName.valid(TmuxName.suggest()), isTrue);
      }
    });

    test('builders refuse unsafe names (no injection path)', () {
      for (final bad in ["x'; reboot; '", r'$(id)', 'a b']) {
        expect(() => TmuxCommands.create(bad), throwsArgumentError);
        expect(() => TmuxCommands.attach(bad), throwsArgumentError);
        expect(() => TmuxCommands.kill(bad), throwsArgumentError);
      }
      expect(TmuxCommands.attach('web'), "exec tmux attach-session -t '=web'");
      expect(TmuxCommands.kill('web'), "tmux kill-session -t '=web'");
      expect(TmuxCommands.create('web'), "tmux new-session -d -s 'web'");
    });
  });

  group('parsing', () {
    test('probe', () {
      expect(parseProbe(const ExecResult(0, 'tmux 3.5a\n', '')), isA<TmuxReady>().having((r) => r.version, 'v', '3.5a'));
      expect(parseProbe(const ExecResult(0, 'tmux next-3.6\n', '')), isA<TmuxReady>());
      expect(parseProbe(const ExecResult(1, '', '')), isA<TmuxMissing>());
      expect(parseProbe(const ExecResult(0, 'something else', '')), isA<TmuxMissing>());
    });

    test('list', () {
      // As tmux prints it: id, created, attached, windows, then the name.
      final s = parseList(const ExecResult(0, '\$0 1764490000 1 2 web\n\$3 1764490100 0 1 my session; rm\ngarbage\n\$x 1 0 1 bad\n\$4 1 0 1\n', ''));
      expect(s.map((e) => e.name), ['web', 'my session; rm']);
      expect(s[0].attached, 1);
      expect(s[0].windows, 2);
      expect(s[0].manageable, isTrue);
      expect(s[1].manageable, isFalse, reason: 'shown, but never put into a command');
    });

    test('no server means no sessions; other errors surface', () {
      expect(parseList(const ExecResult(1, '', 'no server running on /tmp/tmux-1000/default\n')), isEmpty);
      expect(parseList(const ExecResult(1, '', 'error connecting to /tmp/tmux-1000/default (No such file or directory)\n')), isEmpty);
      expect(() => parseList(const ExecResult(1, '', 'permission denied\n')), throwsA(isA<TmuxError>()));
    });
  });

  test('confirm rejects a recreated session with the same name', () async {
    var created = 1764490000;
    final c = TmuxClient((cmd) async => ExecResult(0, '\$0 $created 0 1 web\n', ''));
    final s = (await c.list()).single;
    expect(await c.confirm(s), isNotNull);
    created++;
    expect(await c.confirm(s), isNull);
  });
}
