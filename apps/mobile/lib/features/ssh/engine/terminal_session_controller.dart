import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:xterm/xterm.dart';
import '../domain/endpoint.dart';
import '../data/event_log.dart';
import 'host_key_verifier.dart';
import 'link_health.dart';
import 'tmux.dart';
import 'sftp.dart';
import 'ssh_transport.dart';

enum TerminalPhase { idle, connecting, connected, reconnecting, closed, failed }

/// Asks the user before sending text that would run more than one line.
typedef PasteConfirm = Future<bool> Function(String text);

/// Sign-in for a reconnect. Not [interactive]: only what the vault holds
/// (null if it would have to ask). [interactive]: may ask the user.
typedef Reauth = Future<SshAuth?> Function({required bool interactive});

/// One live terminal tab: owns the transport, the PTY and the emulator, and
/// is the only thing that writes to the socket. Views send intents
/// (connect, key, paste, resize, close) and listen for [phase].
///
/// Input is never replayed. A plain shell that drops stays dropped until the
/// user reconnects (a fresh shell in the same tab). A tab attached to tmux
/// ([autoReconnect]) reattaches by itself with backoff: attaching runs no
/// command, so nothing can run twice; the session's programs kept running.
class TerminalSessionController extends ChangeNotifier {
  TerminalSessionController({SshTransport Function()? transportFactory, this.scrollback = 5000, this.reauth, this.autoReconnect = false, this.policy = const ReconnectPolicy()})
      : _newTransport = transportFactory {
    terminal = Terminal(maxLines: scrollback, onOutput: _fromTerminal, onResize: _onResize);
    // OSC 52 (clipboard), OSC 8 (links) and other private OSCs: xterm hands
    // them to onPrivateOSC, which is left unset, so they are dropped. Titles
    // set by the remote are ignored too.
  }

  final SshTransport Function()? _newTransport;
  final int scrollback;
  late final Terminal terminal;
  final Reauth? reauth;
  final bool autoReconnect;
  final ReconnectPolicy policy;

  /// Connection history (Logs › History). Transitions only.
  void Function(SshEvent e)? onEvent;
  void _event(SshEventKind k, {String detail = '', int? ms}) => onEvent?.call(SshEvent(DateTime.now(), k, detail: detail, ms: ms));
  LinkQuality _lastQuality = LinkQuality.unknown;
  final _stallClock = Stopwatch();

  TerminalPhase phase = TerminalPhase.idle;
  SshError? error;
  HostKeyVerifier? verifier;

  /// Connection quality from the transport's pings.
  final health = ValueNotifier(const LinkHealth());
  /// Why the last connection ended, for the banner (null: user closed it).
  String? lostReason;
  /// While [TerminalPhase.reconnecting]: when the next attempt starts.
  DateTime? nextRetryAt;
  int attempt = 0;

  /// One-shot modifiers from the key bar; cleared after the next key.
  bool ctrl = false, alt = false;

  PasteConfirm? confirmPaste;

  SshTransport? _transport;
  PtyChannel? _pty;
  StreamSubscription<Uint8List>? _out;
  ByteConversionSink? _decoder;
  OutputPump? _pump;
  Timer? _resizeDebounce, _retry, _tail;
  /// tmux identity checks that failed in a row (exit 76). Reconnecting
  /// succeeds each time, so `attempt` alone would never give up.
  int _checkFails = 0;
  DateTime? _openedAt;
  int _gen = 0;
  bool _disposed = false;
  HostEndpoint? _endpoint;
  String? _command;

  /// [command], when set, runs instead of a login shell (e.g. a validated
  /// `tmux attach-session`).
  Future<void> connect(HostEndpoint endpoint, SshAuth auth, HostKeyVerifier verifier, {String? command}) async {
    if (phase == TerminalPhase.connecting || phase == TerminalPhase.connected) return;
    this.verifier = verifier;
    _endpoint = endpoint;
    _command = command;
    error = null;
    lostReason = null;
    _set(TerminalPhase.connecting);
    final sw = Stopwatch()..start();
    final e = await _open(auth);
    if (e != null) {
      error = e;
      _event(SshEventKind.failed, detail: _failText(e.kind));
      _set(TerminalPhase.failed);
    } else if (phase == TerminalPhase.connected) {
      _event(SshEventKind.connected, detail: command == null ? 'shell' : 'tmux', ms: sw.elapsedMilliseconds);
    }
  }

  static String _failText(SshFailure k) => switch (k) {
        SshFailure.hostKeyChanged => 'blocked: server key changed',
        SshFailure.hostKeyUnknownDeclined => 'server key not trusted',
        SshFailure.hostKeyStoreDamaged => 'saved server keys unreadable',
        SshFailure.authRejected => 'sign-in rejected',
        SshFailure.badKey => 'key could not be opened',
        SshFailure.timeout => 'timed out',
        SshFailure.network => 'host unreachable',
        SshFailure.closed => 'connection closed early',
      };

  /// Opens transport + PTY. Returns the error instead of changing [phase] on
  /// failure, so first connects and reconnects can treat it differently.
  Future<SshError?> _open(SshAuth auth) async {
    final gen = ++_gen;
    final transport = (_newTransport ?? _defaultTransport)();
    _transport = transport;
    try {
      await transport.connect(_endpoint!, auth, verifier!);
      if (gen != _gen) {
        transport.close();
        return null;
      }
      final pty = await transport.openPty(cols: terminal.viewWidth, rows: terminal.viewHeight, command: _command);
      if (gen != _gen) {
        pty.close();
        transport.close();
        return null;
      }
      _pty = pty;
      transport.health.addListener(_healthChanged);
      // One decoder for the whole stream: a UTF-8 character split across two
      // packets is joined, not replaced.
      _decoder = const Utf8Decoder(allowMalformed: true).startChunkedConversion(_ForwardSink(terminal.write));
      final pump = OutputPump(_decoder!.add);
      _pump = pump;
      var outDone = false;
      _openedAt = DateTime.now();
      _out = pty.output.listen((b) {
        pump.add(b);
        // Still arriving after the channel closed: wait a little longer.
        if (_tail != null) _armTail(gen);
      }, onDone: () {
        outDone = true;
        _ended(gen);
      }, onError: (_) => _ended(gen));
      pump.source = _out;
      pty.done.whenComplete(() {
        if (outDone || gen != _gen) return _ended(gen);
        // The channel closed, but its last output can still be queued in
        // the stream (it is paused while the terminal catches up). Let it
        // all in, then end on the stream's own done; give up after 2 s.
        pump.source = null;
        final o = _out;
        while (o != null && o.isPaused) {
          o.resume();
        }
        _armTail(gen);
      });
      attempt = 0;
      nextRetryAt = null;
      lostReason = null;
      _set(TerminalPhase.connected);
      return null;
    } on SshError catch (e) {
      if (gen != _gen) return null;
      _teardown();
      return e;
    } catch (e) {
      if (gen != _gen) return null;
      _teardown();
      return SshError(SshFailure.closed, e.runtimeType.toString());
    }
  }

  void _healthChanged() {
    final t = _transport;
    if (t == null) return;
    final h = t.health.value;
    health.value = h;
    if (checking && h.quality != LinkQuality.unknown) _endChecking();
    if (h.quality == LinkQuality.stalled && _lastQuality != LinkQuality.stalled) {
      _stallClock
        ..reset()
        ..start();
      // The host had already been silent this long when we called it stalled.
      _silentBeforeStall = h.waitingMs ?? 0;
      _event(SshEventKind.stalled, ms: _lastRtt);
    } else if (_lastQuality == LinkQuality.stalled && h.quality != LinkQuality.stalled && h.quality != LinkQuality.lost) {
      _event(SshEventKind.recovered, ms: _silentBeforeStall + _stallClock.elapsedMilliseconds);
    }
    if (h.rttMs != null) _lastRtt = h.rttMs;
    _lastQuality = h.quality;
  }

  int? _lastRtt;
  int _silentBeforeStall = 0;

  /// Ping now, e.g. when the app returns to the foreground after a while.
  /// Ping now, after the app comes back: until the answer, the tab says
  /// "Checking connection…" instead of the last (possibly stale) state.
  void checkNow() {
    final t = _transport;
    if (t == null) return;
    if (phase == TerminalPhase.connected && !checking) {
      checking = true;
      notifyListeners();
      // Never stuck: a ping that fails produces no new health value, and
      // the stall/lost path reports within this time anyway.
      _checkingTimeout?.cancel();
      _checkingTimeout = Timer(const Duration(seconds: 10), _endChecking);
    }
    t.checkNow();
  }

  /// True from [checkNow] until the next health result (reply or stall),
  /// a phase change, or 10 s.
  bool checking = false;
  Timer? _checkingTimeout;

  void _endChecking() {
    _checkingTimeout?.cancel();
    if (!checking) return;
    checking = false;
    if (!_disposed) notifyListeners();
  }

  /// Runs a command on this connection (no PTY). Only while connected.
  Future<ExecResult> exec(String command) {
    final t = _transport;
    if (t == null || phase != TerminalPhase.connected) throw StateError('Not connected');
    return t.exec(command);
  }

  /// Streams a command's output on this connection (e.g. a log). Only
  /// while connected.
  Future<ExecStream> stream(String command) {
    final t = _transport;
    if (t == null || phase != TerminalPhase.connected) throw StateError('Not connected');
    return t.stream(command);
  }

  /// Opens SFTP on this connection. Only while connected.
  Future<RemoteFs> sftp() {
    final t = _transport;
    if (t == null || phase != TerminalPhase.connected) throw StateError('Not connected');
    return t.sftp();
  }

  static SshTransport _defaultTransport() => throw StateError('No transport factory');

  /// Ends the session 2 s after the last output, if the stream itself
  /// never says it is done.
  void _armTail(int gen) {
    _tail?.cancel();
    _tail = Timer(const Duration(seconds: 2), () => _ended(gen));
  }

  void _ended(int gen) {
    if (gen != _gen || phase != TerminalPhase.connected) return;
    // Show everything that arrived before saying the connection ended.
    _pump?.flush();
    final silent = _transport?.lostNoReply ?? false;
    var exit = silent ? null : _pty?.exitCode;
    _teardown();
    // The tmux identity check could not run (tmux busy or an odd error):
    // nothing is known about the session, so treat it like a dropped link.
    final checkFailed = autoReconnect && exit == TmuxCommands.checkFailedExit;
    if (checkFailed) {
      exit = null;
      // A session that ran a while was attached; this failure is new.
      final ran = _openedAt != null && DateTime.now().difference(_openedAt!) > const Duration(seconds: 10);
      _checkFails = ran ? 1 : _checkFails + 1;
      if (_checkFails >= 3) {
        lostReason = 'Could not check the tmux session on the host (3 times). Tap Reconnect to try again.';
        _event(SshEventKind.gaveUp, detail: 'tmux check failed 3 times');
        terminal.write('\r\n\x1b[2m[$lostReason]\x1b[0m\r\n');
        _set(TerminalPhase.closed);
        return;
      }
    } else {
      _checkFails = 0;
    }
    if (exit != null) {
      // The command ended on the host (the shell's `exit`, a tmux detach or
      // the session ending): the link is fine, so nothing reconnects.
      endedOnHost = true;
      final tmux = autoReconnect;
      if (tmux && exit == TmuxCommands.goneExit) {
        tmuxGone = true;
        lostReason = 'This tmux session has ended or was replaced, so nothing was attached.';
        _event(SshEventKind.disconnected, detail: 'tmux session gone');
        terminal.write('\r\n\x1b[2m[$lostReason]\x1b[0m\r\n');
        _set(TerminalPhase.closed);
        return;
      }
      lostReason = tmux ? 'Detached from tmux, or the session ended.' : 'The shell ended (exit $exit).';
      _event(SshEventKind.disconnected, detail: tmux ? 'tmux detached or ended' : 'shell ended (exit $exit)');
      terminal.write('\r\n\x1b[2m[${tmux ? 'Detached from tmux, or the session ended' : 'The shell ended (exit $exit)'}. Nothing will be reattached automatically.]\x1b[0m\r\n');
      _set(TerminalPhase.closed);
      return;
    }
    lostReason = checkFailed
        ? 'Could not check the tmux session on the host.'
        : silent
            ? 'No reply from the host for a while (the network changed or dropped).'
            : 'The connection closed.';
    _event(SshEventKind.lost, detail: checkFailed ? 'tmux check failed' : silent ? 'no reply (network)' : 'closed by the host or network');
    _lastQuality = LinkQuality.unknown;
    if (autoReconnect && reauth != null) {
      terminal.write('\r\n\x1b[2m[Connection lost. Reattaching to the tmux session; nothing you typed is resent.]\x1b[0m\r\n');
      _event(SshEventKind.reconnecting, detail: 'reattaching tmux');
      _set(TerminalPhase.reconnecting);
      _scheduleRetry();
    } else {
      terminal.write('\r\n\x1b[2m[Disconnected. Nothing will be resent; check the host before running anything again.]\x1b[0m\r\n');
      _set(TerminalPhase.closed);
    }
  }

  void _scheduleRetry() {
    _retry?.cancel();
    final d = policy.delay(attempt);
    if (d == null) {
      nextRetryAt = null;
      lostReason = 'Gave up after $attempt attempts. Tap Reconnect when the network is back.';
      _event(SshEventKind.gaveUp, detail: '$attempt attempts');
      _set(TerminalPhase.closed);
      return;
    }
    nextRetryAt = DateTime.now().add(d);
    notifyListeners();
    _retry = Timer(d, () => _tryReconnect(interactive: false));
  }

  static const _needsUser = {SshFailure.hostKeyChanged, SshFailure.hostKeyUnknownDeclined, SshFailure.hostKeyStoreDamaged, SshFailure.authRejected, SshFailure.badKey};

  Future<void> _tryReconnect({required bool interactive}) async {
    final r = reauth;
    if (r == null || _endpoint == null || verifier == null) return;
    _retry?.cancel();
    nextRetryAt = null;
    _set(TerminalPhase.reconnecting);
    final auth = await r(interactive: interactive);
    if (_disposed || phase != TerminalPhase.reconnecting) return;
    if (auth == null) {
      lostReason = interactive ? lostReason : 'Reconnecting needs your password or passphrase. Tap Reconnect.';
      _set(TerminalPhase.closed);
      return;
    }
    final tries = attempt + 1;
    final sw = Stopwatch()..start();
    final e = await _open(auth);
    if (e == null && phase == TerminalPhase.connected) _event(SshEventKind.reconnected, detail: _byUser ? 'by you' : (tries == 1 ? '1 attempt' : '$tries attempts'), ms: sw.elapsedMilliseconds);
    _byUser = false;
    if (e == null || _disposed || phase != TerminalPhase.reconnecting) return;
    if (_needsUser.contains(e.kind)) {
      // These need the user; retrying would not help (and must not hammer a
      // server that refused us).
      error = e;
      _set(TerminalPhase.failed);
      return;
    }
    attempt++;
    if (autoReconnect && !interactive) {
      _scheduleRetry();
    } else {
      lostReason = 'Could not reach the host (${e.kind.name}).';
      _set(TerminalPhase.closed);
    }
  }

  /// User's Reconnect: same tab and scrollback, a new connection (a new
  /// shell, or the same tmux session). May ask for a password.
  Future<void> reconnectNow() async {
    if (!canReconnect) return;
    // From a closed/failed tab this is the user's own reconnect: log it, so
    // History never shows a "Reconnected" out of nowhere.
    if (phase != TerminalPhase.reconnecting) _event(SshEventKind.reconnecting, detail: 'by you');
    _byUser = true;
    endedOnHost = false;
    attempt = 0;
    _checkFails = 0;
    error = null;
    _set(TerminalPhase.reconnecting);
    await _tryReconnect(interactive: true);
  }

  bool _byUser = false;

  /// The last end was the remote command finishing (exit status), not the
  /// connection: a detach or `exit`, said calmly rather than as a loss.
  bool endedOnHost = false;

  /// The tmux session this tab was for no longer exists (or is a different
  /// one under the same name): attaching again cannot help.
  bool tmuxGone = false;

  /// Used for every later (re)attach, e.g. once the session's identity is
  /// known.
  void setCommand(String command) => _command = command;

  bool get canReconnect =>
      reauth != null &&
      _endpoint != null &&
      (phase == TerminalPhase.closed || phase == TerminalPhase.reconnecting || (phase == TerminalPhase.failed && !const {SshFailure.hostKeyChanged, SshFailure.hostKeyStoreDamaged}.contains(error?.kind)));

  /// If an automatic reconnect is waiting out its backoff, try now (e.g. the
  /// app came back to the foreground, likely on a working network).
  void retrySoon() {
    if (phase == TerminalPhase.reconnecting && nextRetryAt != null) {
      _retry?.cancel();
      _retry = Timer(const Duration(milliseconds: 300), () => _tryReconnect(interactive: false));
    }
  }

  /// Stops automatic reconnecting.
  void stopReconnecting() {
    _retry?.cancel();
    nextRetryAt = null;
    if (phase == TerminalPhase.reconnecting) {
      lostReason = 'Reconnecting stopped.';
      _set(TerminalPhase.closed);
    }
  }

  /// Bytes the emulator wants to send: typed text, key sequences, terminal
  /// replies (cursor reports) and pastes.
  void _fromTerminal(String data) {
    if (data.isEmpty) return;
    var out = data;
    if (ctrl || alt) {
      out = applyModifiers(out, ctrl: ctrl, alt: alt);
      ctrl = alt = false;
      notifyListeners();
    }
    if (_looksLikePaste(out)) {
      // A soft-keyboard paste arrives as one text chunk; ask first, like the
      // Paste button does.
      unawaited(paste(out));
      return;
    }
    _write(out);
  }

  /// Multi-character input containing a line break would run commands.
  static bool _looksLikePaste(String s) => s.length > 1 && !s.startsWith('\x1b') && (s.contains('\n') || s.contains('\r'));

  bool _pasting = false;

  /// Sends [text] as a paste: bracketed if the remote program asked for it,
  /// never with an Enter added, and only after confirmation if it has more
  /// than one line.
  Future<void> paste(String text) async {
    if (text.isEmpty || phase != TerminalPhase.connected || _pasting) return;
    final multiline = text.contains('\n') || text.contains('\r');
    if (multiline) {
      final ask = confirmPaste;
      _pasting = true;
      final ok = ask != null && await ask(text);
      _pasting = false;
      if (!ok || phase != TerminalPhase.connected) return;
    }
    final sink = terminal.onOutput;
    terminal.onOutput = _write; // the paste wrapper must not be re-checked
    try {
      terminal.paste(text);
    } finally {
      terminal.onOutput = sink;
    }
  }

  void _write(String s) {
    final pty = _pty;
    if (pty == null || phase != TerminalPhase.connected) return;
    pty.write(Uint8List.fromList(utf8.encode(s)));
  }

  /// Key bar: a special key, with any latched modifiers.
  void key(TerminalKey k) {
    final c = ctrl, a = alt;
    ctrl = alt = false;
    terminal.keyInput(k, ctrl: c, alt: a);
    notifyListeners();
  }

  /// Key bar: literal text such as `|` or `~`.
  void text(String s) => terminal.textInput(s);

  void toggleCtrl() {
    ctrl = !ctrl;
    notifyListeners();
  }

  void toggleAlt() {
    alt = !alt;
    notifyListeners();
  }

  void _onResize(int cols, int rows, int pw, int ph) {
    _resizeDebounce?.cancel();
    _resizeDebounce = Timer(const Duration(milliseconds: 120), () => _pty?.resize(cols, rows));
  }

  /// Closes the shell and the connection. Safe to call more than once.
  void close() {
    if (phase == TerminalPhase.connected || phase == TerminalPhase.reconnecting) _event(SshEventKind.disconnected, detail: 'by you');
    _retry?.cancel();
    nextRetryAt = null;
    _gen++;
    final was = phase;
    _teardown();
    if (was == TerminalPhase.connecting || was == TerminalPhase.connected || was == TerminalPhase.reconnecting) _set(TerminalPhase.closed);
  }

  void _teardown() {
    _transport?.health.removeListener(_healthChanged);
    if (!_disposed) health.value = const LinkHealth();
    _resizeDebounce?.cancel();
    _resizeDebounce = null;
    _tail?.cancel();
    _tail = null;
    _out?.cancel();
    _out = null;
    _pump?.close();
    _pump = null;
    try {
      _decoder?.close();
    } catch (_) {}
    _decoder = null;
    _pty?.close();
    _pty = null;
    _transport?.close();
    _transport = null;
  }

  void _set(TerminalPhase p) {
    phase = p;
    // A check only means something on the connection it was started on.
    if (p != TerminalPhase.connected) {
      checking = false;
      _checkingTimeout?.cancel();
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _checkingTimeout?.cancel();
    close();
    health.dispose();
    super.dispose();
  }
}

/// Hands each decoded chunk on as it arrives (withCallback would buffer
/// everything until close).
class _ForwardSink implements Sink<String> {
  _ForwardSink(this.onChunk);
  final void Function(String) onChunk;
  @override
  void add(String data) {
    if (data.isNotEmpty) onChunk(data);
  }

  @override
  void close() {}
}

/// Ctrl/Alt from the key bar applied to the next typed character.
@visibleForTesting
String applyModifiers(String s, {required bool ctrl, required bool alt}) {
  if (s.length != 1) return s;
  var out = s;
  if (ctrl) {
    final c = s.toLowerCase().codeUnitAt(0);
    if (c >= 0x61 && c <= 0x7a) {
      out = String.fromCharCode(c - 0x60);
    } else if (c >= 0x5b && c <= 0x5f) {
      out = String.fromCharCode(c - 0x40);
    } else if (c == 0x20 || c == 0x40) {
      out = '\x00';
    } else if (c == 0x3f) {
      out = '\x7f';
    }
  }
  return alt ? '\x1b$out' : out;
}

/// Feeds terminal output under a time budget (by default at most 8 ms of
/// parsing per 16 ms window), so a flood (`cat` of a big file, `seq 1 300000`)
/// never saturates the UI thread: frames still draw, and Ctrl-C and Back
/// still work. Interactive output goes straight through. A large backlog
/// pauses reading the channel, which lets SSH flow control slow the server
/// down instead of filling memory.
class OutputPump {
  OutputPump(this.sink, {this.window = const Duration(milliseconds: 16), this.budget = const Duration(milliseconds: 8), this.high = 4 << 20, this.low = 1 << 20});
  final void Function(List<int>) sink;
  final Duration window, budget;
  final int high, low;
  StreamSubscription<Object?>? source;
  final _q = Queue<List<int>>();
  final _clock = Stopwatch()..start();
  int _bytes = 0, _winStart = 0, _winWork = 0;
  Timer? _timer;
  bool _closed = false;
  int get pending => _bytes;

  void add(List<int> b) {
    if (_closed || b.isEmpty) return;
    _q.add(b);
    _bytes += b.length;
    final s = source;
    if (_bytes > high && s != null && !s.isPaused) s.pause();
    if (_timer == null) _pump();
  }

  void _pump() {
    final now = _clock.elapsedMicroseconds;
    if (now - _winStart >= window.inMicroseconds) {
      _winStart = now;
      _winWork = 0;
    }
    while (_q.isNotEmpty && !_closed && _winWork < budget.inMicroseconds) {
      final t0 = _clock.elapsedMicroseconds;
      final b = _q.removeFirst();
      _bytes -= b.length;
      sink(b);
      _winWork += _clock.elapsedMicroseconds - t0;
    }
    final s = source;
    if (_bytes < low && s != null && s.isPaused) s.resume();
    if (_q.isNotEmpty && !_closed && _timer == null) {
      final wait = window.inMicroseconds - (_clock.elapsedMicroseconds - _winStart);
      _timer = Timer(Duration(microseconds: wait < 1000 ? 1000 : wait), () {
        _timer = null;
        _pump();
      });
    }
  }

  /// Writes out everything queued now (e.g. before an end-of-session note).
  void flush() {
    _timer?.cancel();
    _timer = null;
    while (_q.isNotEmpty && !_closed) {
      final b = _q.removeFirst();
      _bytes -= b.length;
      sink(b);
    }
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    _timer = null;
    _q.clear();
    _bytes = 0;
  }
}
