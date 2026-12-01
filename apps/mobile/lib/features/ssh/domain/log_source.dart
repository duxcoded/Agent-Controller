/// A log to watch on a host, saved with the host. Commands come from this
/// fixed, read-only grammar; what the user typed is checked and quoted, never
/// pasted into a shell as is.
enum LogKind { file, journal, docker }

class LogSource {
  const LogSource({required this.id, required this.kind, required this.target, this.label = '', this.lines = 200});
  final String id;
  final LogKind kind;
  /// file: absolute or `~/` path. journal: systemd unit, or '' for all.
  /// docker: container name or id.
  final String target;
  final String label;
  /// History shown before following (10–2000).
  final int lines;

  String get title => label.isNotEmpty
      ? label
      : switch (kind) {
          LogKind.file => target,
          LogKind.journal => target.isEmpty ? 'System journal' : 'journal · $target',
          LogKind.docker => 'docker · $target',
        };

  static final _unit = RegExp(r'^[A-Za-z0-9@._:\-]{1,128}$');
  static final _container = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.\-]{0,127}$');
  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  /// Null when [target] is acceptable for [kind], else why not.
  static String? check(LogKind kind, String target) {
    switch (kind) {
      case LogKind.file:
        if (target.isEmpty || target.length > 512) return 'Enter a path (up to 512 characters).';
        if (_control.hasMatch(target)) return 'The path has a control character.';
        if (!(target.startsWith('/') || target.startsWith('~/'))) return 'Use an absolute path (/var/log/…) or one under ~/.';
        return null;
      case LogKind.journal:
        return target.isEmpty || _unit.hasMatch(target) ? null : 'A unit name uses letters, digits and @ . _ : -';
      case LogKind.docker:
        return _container.hasMatch(target) ? null : 'A container name uses letters, digits and _ . -';
    }
  }

  /// POSIX single quotes: the only character that needs care is ' itself.
  static String quote(String s) => "'${s.replaceAll("'", r"'\''")}'";

  /// The command for this source. Throws [ArgumentError] if the source does
  /// not pass [check] (it cannot be built from unchecked input).
  String command() {
    final why = check(kind, target);
    if (why != null) throw ArgumentError(why);
    final n = lines.clamp(10, 2000);
    switch (kind) {
      case LogKind.file:
        // `~/` stays outside the quotes so the shell expands it; the rest is quoted.
        final path = target.startsWith('~/') ? '~/${quote(target.substring(2))}' : quote(target);
        return 'tail -n $n -F -- $path';
      case LogKind.journal:
        return target.isEmpty ? 'journalctl --no-pager -n $n -f' : 'journalctl --no-pager -n $n -f -u ${quote(target)}';
      case LogKind.docker:
        return 'docker logs --tail $n -f ${quote(target)}';
    }
  }

  Map<String, Object> toJson() => {'id': id, 'kind': kind.name, 'target': target, if (label.isNotEmpty) 'label': label, 'lines': lines};

  static LogSource? fromJson(Object? v) {
    if (v is! Map) return null;
    final id = v['id'], kind = v['kind'], target = v['target'], label = v['label'] ?? '', lines = v['lines'];
    if (id is! String || id.isEmpty || id.length > 64 || target is! String || label is! String || label.length > 80 || lines is! int) return null;
    final k = LogKind.values.where((e) => e.name == kind).firstOrNull;
    if (k == null || check(k, target) != null) return null;
    return LogSource(id: id, kind: k, target: target, label: label, lines: lines);
  }
}

/// Lines worth calling out: errors and warnings, by the words logs use.
final logErrorPattern = RegExp(r'\b(error|err|fatal|panic|crit(ical)?|exception|traceback|fail(ed|ure)?)\b', caseSensitive: false);
final logWarnPattern = RegExp(r'\b(warn(ing)?)\b', caseSensitive: false);
