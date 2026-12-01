import 'dart:math';
import 'ssh_transport.dart';

/// tmux on a host, driven through a fixed command grammar. Nothing typed by
/// the user or returned by the server is pasted into a command unless it
/// matches [TmuxName.valid]; such names need no quoting, and are single-quoted
/// anyway. Session ids (`$3`) are checked the same way.
///
/// tmux is optional: it is never installed, and the host is only probed when
/// the user opens the tmux sheet.
class TmuxName {
  static final _re = RegExp(r'^[A-Za-z0-9_-]{1,32}$');
  static bool valid(String name) => _re.hasMatch(name);

  /// `pygg-` and 4 random characters.
  static String suggest() {
    const a = 'abcdefghjkmnpqrstuvwxyz23456789';
    final r = Random.secure();
    return 'pygg-${List.generate(4, (_) => a[r.nextInt(a.length)]).join()}';
  }
}

class TmuxSession {
  const TmuxSession({required this.id, required this.name, required this.created, required this.attached, required this.windows});
  /// tmux session id, e.g. `$3`. Unique only while the tmux server runs.
  final String id;
  final String name;
  final DateTime created;
  /// Clients attached right now (other phones, a PC terminal…).
  final int attached;
  final int windows;

  /// Only sessions with a safe name can be attached or terminated from here.
  bool get manageable => TmuxName.valid(name);
}

sealed class TmuxProbe {
  const TmuxProbe();
}

class TmuxMissing extends TmuxProbe {
  const TmuxMissing();
}

class TmuxReady extends TmuxProbe {
  const TmuxReady(this.version);
  final String version;
}

class TmuxError implements Exception {
  const TmuxError(this.message);
  final String message;
  @override
  String toString() => message;
}

typedef Exec = Future<ExecResult> Function(String command);

/// The command grammar. Every builder is pure and tested.
abstract final class TmuxCommands {
  static const probe = 'command -v tmux >/dev/null 2>&1 && tmux -V';
  /// Numbers first, name last: tmux turns tabs in -F output into "_", and a
  /// name may contain spaces, so everything after the 4th space is the name.
  static const list = "tmux list-sessions -F '#{session_id} #{session_created} #{session_attached} #{session_windows} #{session_name}'";

  static String create(String name) {
    _check(name);
    return "tmux new-session -d -s '$name'";
  }

  /// Attach by exact name (`=`), so `web` never matches `web2`.
  static String attach(String name) {
    _check(name);
    return "exec tmux attach-session -t '=$name'";
  }

  /// Exit status of [attachSame] when tmux confirms the session is gone or
  /// is a different one.
  static const goneExit = 75;

  /// Exit status of [attachSame] when the check itself failed (tmux busy,
  /// an odd error): nothing is known, so the app tries again later.
  static const checkFailedExit = 76;

  /// Attaches only if a session called [name] still has this creation time:
  /// a session recreated under the same name (after a reboot, or by someone
  /// else) is a different one and is never attached by surprise. Checked
  /// on the host, on the same connection.
  static String attachSame(String name, DateTime created) {
    _check(name);
    final epoch = created.millisecondsSinceEpoch ~/ 1000;
    return "c=\$(tmux display-message -p -t '=$name:' '#{session_created}' 2>&1); s=\$?; "
        "if [ \$s -eq 0 ] && [ \"\$c\" = '$epoch' ]; then exec tmux attach-session -t '=$name'; fi; "
        "if [ \$s -ne 0 ]; then case \"\$c\" in "
        "*\"can't find session\"*|*'no server running'*|*'error connecting'*'No such file'*) ;; "
        "*) echo \"pygg: could not check the tmux session: \$c\"; exit $checkFailedExit;; esac; fi; "
        "echo 'pygg: this tmux session has ended or was replaced; nothing was attached.'; exit $goneExit";
  }

  /// Prints the session's creation time (seconds since the epoch).
  static String createdOf(String name) {
    _check(name);
    return "tmux display-message -p -t '=$name:' '#{session_created}'";
  }

  static String kill(String name) {
    _check(name);
    return "tmux kill-session -t '=$name'";
  }

  static void _check(String name) {
    if (!TmuxName.valid(name)) throw ArgumentError.value(name, 'name', 'not a safe tmux session name');
  }
}

TmuxProbe parseProbe(ExecResult r) {
  if (!r.ok) return const TmuxMissing();
  final m = RegExp(r'^tmux\s+([0-9A-Za-z][0-9A-Za-z.\-]{0,15})\s*$').firstMatch(r.stdout.trim());
  return m == null ? const TmuxMissing() : TmuxReady(m.group(1)!);
}

final _line = RegExp(r'^(\$[0-9]{1,9}) ([0-9]{1,12}) ([0-9]{1,6}) ([0-9]{1,6}) (.+)$');

/// Parses `list-sessions`. "no server running" means no sessions. Lines that
/// do not have the expected shape are skipped rather than trusted.
List<TmuxSession> parseList(ExecResult r) {
  if (!r.ok) {
    final e = r.stderr.toLowerCase();
    if (e.contains('no server running') || e.contains('no sessions') || e.contains('error connecting')) return const [];
    throw TmuxError(r.stderr.trim().isEmpty ? 'tmux could not list sessions.' : r.stderr.trim().split('\n').first);
  }
  final out = <TmuxSession>[];
  for (final l in r.stdout.split('\n')) {
    final m = _line.firstMatch(l);
    if (m == null) continue;
    out.add(TmuxSession(
      id: m[1]!,
      name: m[5]!,
      created: DateTime.fromMillisecondsSinceEpoch(int.parse(m[2]!) * 1000),
      attached: int.parse(m[3]!),
      windows: int.parse(m[4]!),
    ));
  }
  return out;
}

/// Thin wrapper so the UI never builds command strings itself.
class TmuxClient {
  TmuxClient(this.exec);
  final Exec exec;

  Future<TmuxProbe> probe() async => parseProbe(await exec(TmuxCommands.probe));
  Future<List<TmuxSession>> list() async => parseList(await exec(TmuxCommands.list));

  Future<void> create(String name) async {
    final r = await exec(TmuxCommands.create(name));
    if (!r.ok) {
      final e = r.stderr.trim();
      throw TmuxError(e.contains('duplicate session') ? 'A session called "$name" already exists.' : (e.isEmpty ? 'tmux could not create the session.' : e.split('\n').first));
    }
  }

  /// Ends the session and everything running in it.
  Future<void> kill(TmuxSession s) async {
    final r = await exec(TmuxCommands.kill(s.name));
    if (!r.ok) throw TmuxError(r.stderr.trim().isEmpty ? 'tmux could not end the session.' : r.stderr.trim().split('\n').first);
  }

  /// Re-lists and returns [s] only if the same id and name still exist, so a
  /// session recreated under the same name after a tmux restart is not
  /// mistaken for the one the user picked.
  Future<TmuxSession?> confirm(TmuxSession s) async {
    final now = await list();
    return now.where((x) => x.id == s.id && x.name == s.name && x.created == s.created).firstOrNull;
  }
}
