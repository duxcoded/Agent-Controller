import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/domain/log_source.dart';

/// Runs [cmd] through a real POSIX shell with `tail` replaced by `printf`
/// so we can see exactly which arguments the shell would hand to it.
Future<String?> argsAsShellSees(String cmd) async {
  if (Platform.isWindows) return null; // no /bin/sh here; covered on the fixture
  final r = await Process.run('/bin/sh', ['-c', 'tail() { printf "[%s]" "\$@"; }; $cmd']);
  return r.stdout as String;
}

void main() {
  LogSource f(String p) => LogSource(id: 'a', kind: LogKind.file, target: p);

  test('file: absolute and ~/ paths, quoted', () {
    expect(f('/var/log/syslog').command(), "tail -n 200 -F -- '/var/log/syslog'");
    expect(f('~/app/log.txt').command(), "tail -n 200 -F -- ~/'app/log.txt'");
    expect(f("/tmp/it's here").command(), "tail -n 200 -F -- '/tmp/it'\\''s here'");
  });

  test('file: hostile paths are refused or neutralised', () {
    for (final bad in ['', 'var/log', 'relative', '/tmp/a\nrm -rf ~', '/tmp/\u0000x', 'x' * 600]) {
      expect(LogSource.check(LogKind.file, bad), isNotNull, reason: bad);
      expect(() => f(bad).command(), throwsArgumentError, reason: bad);
    }
    // Shell syntax inside an absolute path is quoted, so it stays text.
    for (final tricky in [r'/tmp/$(id)', '/tmp/`id`', '/tmp/a;id', "/tmp/a'; id; '", '/tmp/a b|c&d']) {
      final cmd = f(tricky).command();
      expect(cmd, startsWith("tail -n 200 -F -- '"), reason: tricky);
    }
  });

  test('journal and docker names are strict', () {
    expect(const LogSource(id: 'j', kind: LogKind.journal, target: '').command(), 'journalctl --no-pager -n 200 -f');
    expect(const LogSource(id: 'j', kind: LogKind.journal, target: 'nginx.service').command(), "journalctl --no-pager -n 200 -f -u 'nginx.service'");
    expect(const LogSource(id: 'd', kind: LogKind.docker, target: 'web_1').command(), "docker logs --tail 200 -f 'web_1'");
    for (final bad in ['nginx; id', r'$(id)', 'a b', "a'b"]) {
      expect(LogSource.check(LogKind.journal, bad), isNotNull, reason: bad);
      expect(LogSource.check(LogKind.docker, bad), isNotNull, reason: bad);
    }
    expect(LogSource.check(LogKind.docker, '-rm'), isNotNull, reason: 'no option-looking names');
  });

  test('lines are clamped', () {
    expect(const LogSource(id: 'x', kind: LogKind.journal, target: '', lines: 999999).command(), contains('-n 2000'));
    expect(const LogSource(id: 'x', kind: LogKind.journal, target: '', lines: 1).command(), contains('-n 10'));
  });

  test('JSON round-trip; damaged entries are rejected', () {
    final s = LogSource(id: 'k', kind: LogKind.file, target: '/var/log/a.log', label: 'App');
    final back = LogSource.fromJson(s.toJson())!;
    expect(back.command(), s.command());
    expect(back.title, 'App');
    expect(LogSource.fromJson({'id': 'k', 'kind': 'file', 'target': 'relative', 'lines': 10}), isNull);
    expect(LogSource.fromJson({'id': 'k', 'kind': 'shell', 'target': '/x', 'lines': 10}), isNull);
  });

  test('a real shell sees exactly one path argument', () async {
    for (final p in [r'/tmp/$(id)', "/tmp/a'; id; '", '/tmp/a b']) {
      final seen = await argsAsShellSees(f(p).command());
      if (seen == null) return markTestSkipped('no POSIX shell on this OS');
      expect(seen, '[-n][200][-F][--][$p]');
    }
  });

  test('error and warning words', () {
    expect(logErrorPattern.hasMatch('2026 ERROR db down'), isTrue);
    expect(logErrorPattern.hasMatch('request failed: 502'), isTrue);
    expect(logErrorPattern.hasMatch('errors=0 ok'), isFalse);
    expect(logWarnPattern.hasMatch('WARN disk 91%'), isTrue);
  });
}
