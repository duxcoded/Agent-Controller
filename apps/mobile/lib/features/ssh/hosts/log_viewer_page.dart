import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../domain/log_source.dart';
import '../engine/link_health.dart';
import '../engine/ssh_transport.dart';

class _Line {
  const _Line(this.text, {this.err = false, this.marker = false});
  final String text;
  final bool err;

  /// A line from the app (e.g. "connection restored"), not from the host.
  final bool marker;
}

/// Why following stopped.
enum LogStop { none, exited, connectionLost, couldNotStart }

/// How the viewer gets its connection back after a drop.
class LogResume {
  const LogResume({this.up, this.reconnect});

  /// When following through an open terminal tab: turns true when that tab
  /// has really reconnected (tmux tabs do it by themselves); the viewer then
  /// resumes on its own. The viewer never reconnects a shell tab itself.
  final ValueListenable<bool>? up;

  /// Opens a fresh connection (host key checked again) for the viewer, only
  /// when the user asks. Returns false if that failed or was cancelled.
  final Future<bool> Function()? reconnect;
}

/// Follows one log on the host (read-only command from [LogSource.command]).
/// Lines are kept in a bounded buffer in memory; nothing is written to disk.
class LogViewerPage extends StatefulWidget {
  const LogViewerPage({super.key, required this.source, required this.hostTitle, required this.open, this.resume, this.link, this.onDispose, this.maxLines = 5000});
  final LogSource source;
  final String hostTitle;

  /// Starts the command on the current connection.
  final Future<ExecStream> Function(String command) open;
  final LogResume? resume;

  /// Health of the connection in use: a stall shows here, since the log
  /// just goes quiet otherwise.
  final ValueListenable<LinkHealth>? link;

  /// Called when leaving (to close a connection opened only for this page).
  final VoidCallback? onDispose;
  final int maxLines;
  @override
  State<LogViewerPage> createState() => _LogViewerPageState();
}

class _LogViewerPageState extends State<LogViewerPage> {
  final lines = <_Line>[];
  final scroll = ScrollController();
  final search = TextEditingController();
  ExecStream? _stream;
  final _subs = <StreamSubscription<String>>[];
  bool running = false, starting = false, follow = true, paused = false, errorsOnly = false, showSearch = false, reconnecting = false;

  /// Lines dropped from the buffer; lines that arrived while not at the bottom.
  int dropped = 0, newBelow = 0;
  LogStop stop = LogStop.none;
  int? exitCode;
  String? startError;
  double fontSize = 12;

  /// Off: one line per log line, scrolled sideways (stack traces, JSON).
  bool wrap = true;
  Timer? _flush, _replayTimer;
  void Function()? _replayFinish;
  final _incoming = <_Line>[];

  /// The last few stderr lines, kept for the "stopped" explanation.
  final _lastErr = <String>[];
  bool _hadDrop = false;

  @override
  void initState() {
    super.initState();
    scroll.addListener(() {
      // Scrolling up stops following the end; reaching the bottom resumes it.
      // This never changes Pause.
      if (!scroll.hasClients) return;
      final atBottom = scroll.position.pixels >= scroll.position.maxScrollExtent - 24;
      if (follow != atBottom) {
        setState(() {
          follow = atBottom;
          if (atBottom) newBelow = 0;
        });
      }
    });
    widget.resume?.up?.addListener(_tabChanged);
    widget.link?.addListener(_linkChanged);
    _start();
  }

  bool get _stalled => running && widget.link?.value.quality == LinkQuality.stalled;
  bool _wasStalled = false;
  void _linkChanged() {
    final s = _stalled;
    if (s || s != _wasStalled) setState(() {});
    _wasStalled = s;
  }

  void _tabChanged() {
    // The tab is back: pick up where we were, marking the gap.
    if (widget.resume?.up?.value == true && stop == LogStop.connectionLost && mounted) _start(afterDrop: true);
  }

  Future<void> _start({bool afterDrop = false}) async {
    if (starting) return;
    starting = true;
    _stop();
    setState(() {
      running = true;
      stop = LogStop.none;
      exitCode = null;
      startError = null;
      _lastErr.clear();
    });
    try {
      final s = await widget.open(widget.source.command());
      starting = false;
      if (!mounted) {
        s.close();
        return;
      }
      _stream = s;
      // After a drop the command starts over and replays its recent lines.
      // Hold that burst briefly, and drop what we already showed (up to the
      // last line we had), so the log doesn't repeat itself.
      List<String>? replay;
      if (afterDrop || _hadDrop) {
        _hadDrop = false;
        // What we already have, in order: shown lines, then any not yet
        // drawn (paused, or received just before the drop).
        final had = [for (final l in [...lines, ..._incoming]) if (!l.marker && !l.err) l.text];
        replay = [];
        void finish() {
          final held = replay;
          if (held == null) return;
          replay = null;
          _replayFinish = null;
          final at = replayOverlap(had, held);
          _incoming.add(_Line(at >= 0 ? '— Connection restored —' : '— Connection restored. Some lines may be missing or repeated. —', marker: true));
          _incoming.addAll([for (final l in held.skip(at + 1)) _Line(l)]);
        }

        _replayFinish = finish;
        _replayTimer = Timer(const Duration(milliseconds: 1500), finish);
      }
      Stream<String> split(Stream<List<int>> b) => b.cast<List<int>>().transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter());
      _subs.add(split(s.stdout).listen((l) => replay != null ? replay!.add(l) : _incoming.add(_Line(l))));
      _subs.add(split(s.stderr).listen((l) {
        _incoming.add(_Line(l, err: true));
        _lastErr.add(l);
        if (_lastErr.length > 3) _lastErr.removeAt(0);
      }));
      // Batch UI updates: a busy log must not rebuild on every line.
      _flush = Timer.periodic(const Duration(milliseconds: 150), (_) => _drain());
      final finishMine = _replayFinish;
      final code = await s.exitCode;
      // Ended within the replay window: keep what arrived, don't drop it
      // (only this stream's window, never a newer one's).
      if (identical(_stream, s)) finishMine?.call();
      if (!mounted || !identical(_stream, s)) return;
      _drain(force: true);
      setState(() {
        running = false;
        exitCode = code;
        // No exit status means the channel went away: the link, not the command.
        stop = code == null ? LogStop.connectionLost : LogStop.exited;
        if (code == null) _hadDrop = true;
      });
      if (code == null && widget.resume?.up?.value == true) {
        // Already back (e.g. a quick blip): resume right away.
        unawaited(Future<void>.delayed(const Duration(milliseconds: 300), () => _tabChanged()));
      }
    } on ArgumentError catch (e) {
      starting = false;
      if (mounted) {
        setState(() {
          running = false;
          stop = LogStop.couldNotStart;
          startError = '${e.message}';
        });
      }
    } catch (_) {
      starting = false;
      if (mounted) {
        setState(() {
          running = false;
          stop = LogStop.connectionLost;
          _hadDrop = lines.isNotEmpty;
        });
      }
    }
  }

  void _drain({bool force = false}) {
    if (!mounted || _incoming.isEmpty) return;
    if (paused && !force) {
      // The display is frozen: hold new lines, bounded like the buffer.
      if (_incoming.length > widget.maxLines) {
        final over = _incoming.length - widget.maxLines;
        _incoming.removeRange(0, over);
        dropped += over;
      }
      setState(() {});
      return;
    }
    final n = _incoming.length;
    lines.addAll(_incoming);
    _incoming.clear();
    if (lines.length > widget.maxLines) {
      final over = lines.length - widget.maxLines;
      lines.removeRange(0, over);
      dropped += over;
    }
    setState(() {
      if (!follow) newBelow += n;
    });
    if (follow) WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
  }

  /// Layout changes (wrap, text size) move every line: stay at the end if
  /// we were following it.
  void _keepEnd() {
    if (follow) WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
  }

  void _toBottom({bool again = true}) {
    if (!scroll.hasClients) return;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    // The list is built lazily: its full length is only known once the last
    // lines are laid out, so check once more on the next frame.
    if (again) WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom(again: false));
  }

  void _setPaused(bool p) {
    setState(() => paused = p);
    if (!p) {
      _drain(force: true);
      setState(() {
        follow = true;
        newBelow = 0;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
    }
  }

  void _stop() {
    _flush?.cancel();
    _replayTimer?.cancel();
    // Lines held for de-duplication are kept, not lost, on a restart.
    _replayFinish?.call();
    // Stop the command on the host first (synchronously, so leaving the page
    // never leaves a `tail -f` running), then drop the listeners.
    _stream?.close();
    _stream = null;
    // Not awaited: cancelling a listener on a dead channel can hang.
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
  }

  Future<void> _reconnect() async {
    final r = widget.resume?.reconnect;
    if (r == null) return _start(afterDrop: true);
    setState(() => reconnecting = true);
    final ok = await r();
    if (!mounted) return;
    setState(() => reconnecting = false);
    if (ok) await _start(afterDrop: true);
  }

  @override
  void dispose() {
    widget.resume?.up?.removeListener(_tabChanged);
    widget.link?.removeListener(_linkChanged);
    _stop();
    scroll.dispose();
    search.dispose();
    widget.onDispose?.call();
    super.dispose();
  }

  bool get _filtering => errorsOnly || search.text.trim().isNotEmpty;

  List<_Line> get _visible {
    final q = search.text.trim().toLowerCase();
    return lines.where((l) {
      if (l.marker) return true;
      if (errorsOnly && !l.err && !logErrorPattern.hasMatch(l.text)) return false;
      if (q.isNotEmpty && !l.text.toLowerCase().contains(q)) return false;
      return true;
    }).toList();
  }

  void _clearFilters() => setState(() {
        errorsOnly = false;
        search.clear();
      });

  Future<void> _copy(List<_Line> v) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Copy ${v.length} lines?'),
        content: const Text('Logs can contain tokens, passwords or personal data. Other apps can read the clipboard.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Copy')),
        ],
      ),
    );
    if (ok != true) return;
    await Clipboard.setData(ClipboardData(text: v.where((l) => !l.marker).map((l) => l.text).join('\n')));
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Copied')));
  }

  String get _stateWord {
    if (_stalled) return 'no reply';
    if (running) return paused ? 'display paused' : 'live';
    return switch (stop) {
      LogStop.connectionLost => 'connection lost',
      LogStop.exited => 'stopped',
      LogStop.couldNotStart => 'not started',
      LogStop.none => 'starting',
    };
  }

  /// The banner under the app bar: why it stopped, and what to do.
  (String, String?, VoidCallback?)? get _notice {
    if (reconnecting) return ('Reconnecting…', null, null);
    if (_stalled) {
      final s = ((widget.link!.value.waitingMs ?? 0) / 1000).round();
      return ('No reply for $s s. New lines will appear if the connection recovers.', null, null);
    }
    switch (stop) {
      case LogStop.connectionLost:
        final waitsForTab = widget.resume?.up != null;
        final canReconnect = widget.resume?.reconnect != null;
        return (
          waitsForTab ? 'Connection lost. Following resumes when the terminal reconnects. Some lines may be missing.' : 'Connection lost. Some lines may be missing.',
          canReconnect ? 'Reconnect and resume' : (waitsForTab ? null : 'Try again'),
          canReconnect ? _reconnect : (waitsForTab ? null : () => _start(afterDrop: true)),
        );
      case LogStop.exited:
        final tool = switch (widget.source.kind) { LogKind.file => 'tail', LogKind.journal => 'journalctl', LogKind.docker => 'docker' };
        final err = _lastErr.join(' ').toLowerCase();
        // Say the likely cause plainly; the host's own message stays in the log.
        final hint = exitCode == 127
            ? '$tool is not installed on this host (or not on its PATH).'
            : err.contains('permission denied')
                ? (widget.source.kind == LogKind.docker ? 'Permission denied: this user may need to be in the docker group.' : 'Permission denied: this user cannot read it.')
                : 'Check the path, permissions and installed tools.';
        return ('Log command stopped (exit code $exitCode). $hint', 'Try again', () => _start());
      case LogStop.couldNotStart:
        return (startError ?? 'Could not start.', 'Try again', () => _start());
      case LogStop.none:
        return null;
    }
  }

  /// With wrapping off, the list is as wide as its longest line (capped)
  /// and scrolls sideways as a whole, so columns stay aligned.
  Widget _unwrapped(List<_Line> v, TextStyle mono, Widget list) {
    if (wrap) return list;
    var longest = 0;
    for (final l in v) {
      if (l.text.length > longest) longest = l.text.length;
    }
    final charW = (mono.fontSize ?? 12) * 0.62;
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SizedBox(width: (longest * charW + 24).clamp(box.maxWidth, 12000.0), child: list),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final v = _visible;
    final mono = TextStyle(fontFamily: 'JetBrainsMono', fontSize: fontSize, height: 1.35);
    final notice = _notice;
    final held = paused ? _incoming.length : 0;
    final dot = _stalled
        ? const Color(0xffd9534f)
        : running
            ? (paused ? const Color(0xffc98a1a) : const Color(0xff2e9e6b))
            : (stop == LogStop.connectionLost ? const Color(0xffd9534f) : const Color(0xff8a8a8a));
    return Scaffold(
      backgroundColor: const Color(0xff1e1e1e),
      appBar: AppBar(
        backgroundColor: const Color(0xff121212),
        foregroundColor: Colors.white,
        toolbarHeight: 52,
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.source.title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
          Row(children: [
            Container(width: 8, height: 8, decoration: BoxDecoration(shape: BoxShape.circle, color: dot)),
            const SizedBox(width: 6),
            Flexible(child: Text('${widget.hostTitle} · $_stateWord · ${lines.length} lines', overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5, color: Colors.white70))),
          ]),
        ]),
        actions: [
          IconButton(tooltip: 'Filter lines', onPressed: () => setState(() => showSearch = !showSearch), icon: Icon(showSearch ? Icons.filter_list_off_rounded : Icons.filter_list_rounded, size: 22)),
          IconButton(
            tooltip: paused ? 'Resume display' : 'Pause display',
            onPressed: running || paused ? () => _setPaused(!paused) : null,
            icon: Icon(paused ? Icons.play_arrow_rounded : Icons.pause_rounded, size: 24),
          ),
          PopupMenuButton<String>(
            tooltip: 'More',
            onSelected: (x) {
              switch (x) {
                case 'errors':
                  setState(() => errorsOnly = !errorsOnly);
                case 'copy':
                  _copy(v);
                case 'wrap':
                  setState(() => wrap = !wrap);
                  _keepEnd();
                case 'bigger':
                  setState(() => fontSize = (fontSize + 1).clamp(9, 18));
                  _keepEnd();
                case 'smaller':
                  setState(() => fontSize = (fontSize - 1).clamp(9, 18));
                  _keepEnd();
                case 'clear':
                  setState(() {
                    lines.clear();
                    dropped = 0;
                    newBelow = 0;
                  });
                case 'restart':
                  _start();
              }
            },
            itemBuilder: (_) => [
              CheckedPopupMenuItem(
                  value: 'errors', checked: errorsOnly, child: const ListTile(contentPadding: EdgeInsets.zero, title: Text('Errors only'), subtitle: Text('Common error words and stderr'))),
              PopupMenuItem(value: 'copy', enabled: v.isNotEmpty, child: Text('Copy ${v.length} lines…')),
              CheckedPopupMenuItem(value: 'wrap', checked: wrap, child: const Text('Wrap lines')),
              PopupMenuItem(value: 'bigger', enabled: fontSize < 18, child: const Text('Larger text')),
              PopupMenuItem(value: 'smaller', enabled: fontSize > 9, child: const Text('Smaller text')),
              const PopupMenuItem(value: 'clear', child: Text('Clear view')),
              const PopupMenuItem(value: 'restart', child: Text('Restart')),
            ],
          ),
        ],
      ),
      body: Column(children: [
        if (showSearch)
          Material(
            color: const Color(0xff161616),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 8),
              child: TextField(
                controller: search,
                autofocus: true,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: 'Filter lines',
                  hintStyle: const TextStyle(color: Colors.white54),
                  prefixIcon: const Icon(Icons.filter_list_rounded, color: Colors.white54),
                  suffixIcon: search.text.isEmpty ? null : IconButton(tooltip: 'Clear filter', onPressed: () => setState(search.clear), icon: const Icon(Icons.close_rounded, color: Colors.white70)),
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
          ),
        if (notice != null)
          Material(
            color: stop == LogStop.connectionLost || _stalled ? const Color(0xff3a2424) : const Color(0xff2a2a2a),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
              child: Row(children: [
                Expanded(child: Text(notice.$1, style: const TextStyle(color: Colors.white, fontSize: 12.5))),
                if (notice.$2 != null) TextButton(onPressed: notice.$3, child: Text(notice.$2!)),
              ]),
            ),
          ),
        if (errorsOnly || dropped > 0 || paused)
          Material(
            color: const Color(0xff222222),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 2, 8, 2),
              child: Wrap(spacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
                if (errorsOnly)
                  InputChip(label: const Text('Errors only'), onDeleted: () => setState(() => errorsOnly = false), deleteButtonTooltipMessage: 'Show all lines', visualDensity: VisualDensity.compact),
                if (paused) Text('Display paused · $held new lines', style: const TextStyle(color: Color(0xffffd180), fontSize: 12)),
                if (dropped > 0) Text('Oldest $dropped lines dropped (keeps ${widget.maxLines}).', style: const TextStyle(color: Colors.white60, fontSize: 12)),
              ]),
            ),
          ),
        Expanded(
          child: v.isEmpty
              ? Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(lines.isNotEmpty && _filtering ? 'No lines match.' : (running ? 'Waiting for lines…' : 'No lines.'), style: const TextStyle(color: Colors.white54)),
                    if (lines.isNotEmpty && _filtering) TextButton(onPressed: _clearFilters, child: const Text('Clear filters')),
                  ]),
                )
              : SelectionArea(
                  child: _unwrapped(
                    v,
                    mono,
                    ListView.builder(
                      controller: scroll,
                      padding: const EdgeInsets.fromLTRB(8, 6, 8, 88),
                      itemCount: v.length,
                      itemBuilder: (_, i) {
                        final l = v[i];
                        if (l.marker) {
                          return Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(l.text, style: mono.copyWith(color: const Color(0xff80cbc4), fontStyle: FontStyle.italic)));
                        }
                        final color = l.err || logErrorPattern.hasMatch(l.text)
                            ? const Color(0xffff8a80)
                            : logWarnPattern.hasMatch(l.text)
                                ? const Color(0xffffd180)
                                : const Color(0xffe0e0e0);
                        return Text(l.text, style: mono.copyWith(color: color), softWrap: wrap);
                      },
                    ),
                  ),
                ),
        ),
      ]),
      floatingActionButton: paused
          ? FloatingActionButton.extended(
              backgroundColor: c.primaryContainer,
              onPressed: () => _setPaused(false),
              icon: const Icon(Icons.play_arrow_rounded),
              label: Text(held > 0 ? 'Resume · $held new' : 'Resume · latest'),
            )
          : !follow && v.isNotEmpty
              ? FloatingActionButton.extended(
                  backgroundColor: c.primaryContainer,
                  onPressed: () {
                    setState(() {
                      follow = true;
                      newBelow = 0;
                    });
                    WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
                  },
                  icon: const Icon(Icons.arrow_downward_rounded),
                  label: Text(newBelow > 0 ? '$newBelow new · Latest' : 'Latest'),
                )
              : null,
    );
  }
}

/// Where the command's replayed lines ([held]) catch up with what we [had]:
/// the index in [held] of our last line, found by matching our last few
/// lines in a row. Returns -1 unless there is exactly one match: when in
/// doubt, keep everything (a repeat is better than a lost line).
@visibleForTesting
int replayOverlap(List<String> had, List<String> held, {int context = 5}) {
  if (had.isEmpty || held.isEmpty) return -1;
  final n = had.length < context ? had.length : context;
  var found = -1;
  for (var k = 0; k < held.length; k++) {
    // Only a full run of our last n lines counts: a short overlap at the
    // start of the replay could be new lines that look the same.
    final m = n;
    if (k + 1 < m) continue;
    var ok = true;
    for (var j = 0; j < m; j++) {
      if (held[k - m + 1 + j] != had[had.length - m + j]) {
        ok = false;
        break;
      }
    }
    if (ok) {
      if (found >= 0) return -1; // ambiguous
      found = k;
    }
  }
  return found;
}
