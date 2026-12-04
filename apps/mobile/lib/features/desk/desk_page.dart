// Remote desktop screen (mockups/1-phone-entry.png screens 3-4, 2-phone-session.png screen 5).
// Asks for control; a PC that only allows viewing gets a view-only session. In control: trackpad
// gestures, the system keyboard and a key bar (docs/remote-desktop/14). Every session can switch
// between the PC's displays.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/e2ee/command_signer.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import 'desk_input.dart';
import 'desk_scroll.dart';
import 'desk_session.dart';
import 'desk_unlock.dart';
import 'desk_view.dart';

class DeskPage extends ConsumerStatefulWidget {
  const DeskPage({super.key, required this.deviceId});
  final String deviceId;
  @override
  ConsumerState<DeskPage> createState() => _DeskPageState();
}

class _DeskPageState extends ConsumerState<DeskPage> with WidgetsBindingObserver {
  DeskSession? _session;
  DeskStage _stage = DeskStage.preparing;
  String? _error, _note;
  int? _texture;
  Timer? _poll, _deadline;
  Map<String, Object?> _state = const {};
  int _lastRendered = 0;
  double _fps = 0;
  bool _chrome = true;
  bool _control = false;
  List<DeskDisplay> _displays = const [];
  int _currentDisplay = 0;
  String _displaysJson = '';
  // Trackpad pointer in 0..1 across the shown display (drawn here, corrected from the PC).
  double _px = 0.5, _py = 0.5;
  DateTime _lastLocal = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastMoveSent = DateTime.fromMillisecondsSinceEpoch(0);
  int _pointers = 0;
  DateTime? _twoDownAt;
  bool _twoMoved = false;
  double _scrollAcc = 0;
  int _seq = 0;
  /// The PC's pointer shape (drawn at its hotspot), and which one it is.
  ui.Image? _cursorImage;
  int _cursorHotX = 0, _cursorHotY = 0, _shapeSeq = 0;
  /// Text focus on the PC (message 132): results seen, and whether the keyboard was opened for one.
  int _focusSeq = 0;
  /// How far the picture is lifted above the phone's keyboard (DeskView.keyboardLift).
  double _lift = 0;
  bool _autoKeyboard = false;
  /// Unlocking the locked PC (docs/remote-desktop/17): the last report seen, a request in flight,
  /// and whether the lock screen is being served (the keyboard then types a password).
  int _unlockSeq = 0;
  bool _unlockBusy = false, _unlocking = false;
  String? _unlockNote;
  bool _dragging = false;
  /// A display was picked: pointer input waits until the PC shows it (Codex round 12, item 4).
  int? _switchingTo;
  DateTime _switchAt = DateTime.fromMillisecondsSinceEpoch(0);
  final _held = <int>{};
  final _keys = TextEditingController(text: _sentinel);
  final _keysFocus = FocusNode();
  static const _sentinel = '  ';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _cursorImage?.dispose();
    _hideTimer?.cancel();
    _flingTimer?.cancel();
    _end();
    _keys.dispose();
    _keysFocus.dispose();
    super.dispose();
  }

  /// Leaving the app ends the session (no reconnect without a fresh, signed request).
  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.paused || s == AppLifecycleState.hidden || s == AppLifecycleState.detached) {
      if (_session != null) setState(() { _end(); _stage = DeskStage.ended; _error = 'The session ended when Pygg Sync went to the background.'; });
    }
  }

  void _end() {
    _poll?.cancel();
    _deadline?.cancel();
    final s = _session;
    _session = null;
    _texture = null;
    _held.clear();
    if (s != null) {
      // Lift anything still held, then close (the PC also lifts on its side).
      s.native.send(deskCtl, deskReleaseMsg).catchError((_) => -1).whenComplete(s.close);
    }
  }

  Device? get _device {
    for (final d in ref.read(devicesProvider).valueOrNull ?? const <Device>[]) {
      if (d.id == widget.deviceId) return d;
    }
    return null;
  }

  Future<void> _open({bool viewOnly = false}) async {
    final config = ref.read(configProvider);
    if (config == null) return setState(() { _stage = DeskStage.ended; _error = 'Connect to your relay first.'; });
    _end();
    // An offer prepared while the PC page was open (none on retry, or when too old).
    final prep = viewOnly ? null : await DeskWarmup.instance.take(widget.deviceId);
    if (!mounted) {
      if (prep != null) { DeskWarmup.instance.native.stop(prep.handle); prep.client.close(); }
      return;
    }
    final perm = viewOnly ? 'view' : 'control';
    final s = DeskSession(config: config, deviceId: widget.deviceId, signer: ref.read(commandSignerProvider), prepared: prep, perm: perm);
    _session = s;
    setState(() { _error = null; _stage = DeskStage.preparing; _texture = null; _state = const {}; _fps = 0; _lastRendered = 0; _displays = const []; _displaysJson = ''; });
    try {
      final texture = await s.open(onStage: (st) { if (mounted && _session == s) setState(() => _stage = st); });
      if (!mounted || _session != s) return;
      setState(() { _texture = texture; _control = s.granted == 'control'; });
      debugPrint('desk session: asked $perm, granted ${s.granted}');
      _poll = Timer.periodic(const Duration(milliseconds: 250), (_) => _refresh(s));
      // The PC ends the session at its deadline; so does this phone, even offline.
      final exp = s.expiresAt;
      if (exp != null) {
        _deadline = Timer(Duration(milliseconds: (exp - DateTime.now().millisecondsSinceEpoch).clamp(0, 3600000)), () {
          if (mounted && _session == s) setState(() { _end(); _stage = DeskStage.ended; _error = 'The session reached its time limit.'; });
        });
      }
    } on DeskFailure catch (e) {
      if (!mounted || _session != s) return;
      // Not allowed to control: view only, with a fresh offer and a new signed request.
      if (perm == 'control' && e.code == 'not_allowed') {
        _note = 'View only: this phone may not control this PC.';
        return _open(viewOnly: true);
      }
      setState(() { _end(); _stage = DeskStage.ended; _error = e.message; });
    }
  }

  Future<void> _refresh(DeskSession s) async {
    final st = await s.native.state();
    final json = _displays.isEmpty || DateTime.now().second % 2 == 0 ? await s.native.displays() : _displaysJson;
    if (!mounted || _session != s) return;
    final unlockReport = _control ? await s.native.unlock() : Uint8List(0);
    if (!mounted || _session != s) return;
    final rendered = (st['rendered'] as num?)?.toInt() ?? 0;
    setState(() {
      // Back on a usable PC (or a UAC prompt): unlocking is over.
      if (((st['pcState'] as num?)?.toInt() ?? 0) != 1 && (_unlocking || _unlockBusy)) {
        if (_unlocking && ((st['pcState'] as num?)?.toInt() ?? 0) == 0) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('PC unlocked'), duration: Duration(seconds: 2)));
          });
        }
        _unlocking = false;
        _unlockBusy = false;
        _unlockNote = null;
        if (_keysFocus.hasFocus) _keysFocus.unfocus();
      }
      _fps = (rendered - _lastRendered) * 4.0;
      _lastRendered = rendered;
      _state = st;
      if (json.isNotEmpty && json != _displaysJson) _readDisplays(json);
      final shapeSeq = (st['shapeSeq'] as num?)?.toInt() ?? 0;
      if (shapeSeq != _shapeSeq) { _shapeSeq = shapeSeq; _loadCursor(s); }
      final focusSeq = (st['focusSeq'] as num?)?.toInt() ?? 0;
      if (focusSeq != _focusSeq) { _focusSeq = focusSeq; if (_control) _textFocus(st['textFocus'] == true); }
      if (_switchingTo != null && _currentDisplay == _switchingTo && DateTime.now().difference(_switchAt) > const Duration(milliseconds: 600)) _switchingTo = null;
      // The PC's pointer wins whenever this phone has not moved it lately.
      if (st['cursorVisible'] == true && DateTime.now().difference(_lastLocal) > const Duration(milliseconds: 400)) {
        _px = ((st['cursorX'] as num?) ?? 0) / 65535;
        _py = ((st['cursorY'] as num?) ?? 0) / 65535;
      }
      if (_stage != DeskStage.live && st['connected'] == true && rendered > 0) {
        _stage = DeskStage.live;
        WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) _showChrome(); });
        s.timings['firstFrame'] = DateTime.now().millisecondsSinceEpoch;
      }
      if (st['closed'] == true) { _end(); _stage = DeskStage.ended; _error = 'The connection to the PC ended.'; }
    });
    _onUnlock(s, unlockReport);
  }

  void _askUnlock() {
    setState(() { _unlockBusy = true; _unlockNote = null; });
    _send(deskCtl, deskWantUnlockMsg());
  }

  /// The PC's challenge (134): confirm it is the user, sign, answer. Its result (135): show the lock
  /// screen and open a password keyboard, or say why not.
  Future<void> _onUnlock(DeskSession s, Uint8List raw) async {
    final r = parseDeskUnlock(raw);
    if (r == null || r.$1 == _unlockSeq) return;
    _unlockSeq = r.$1;
    if (r.$2 == 134) {
      final c = DeskUnlockChallenge.parse(r.$3);
      if (c == null || !_unlockBusy) return; // only a challenge this phone asked for
      final ok = await s.signer.presence.confirm("Confirm it's you to unlock your PC");
      if (!mounted || _session != s) return;
      if (!ok) { setState(() { _unlockBusy = false; _unlockNote = 'Not confirmed on this phone.'; }); return; }
      final keys = await s.signer.keys.loadOrCreate();
      final sig = await keys.sign(c.message());
      if (!mounted || _session != s) return;
      _send(deskCtl, deskUnlockSigMsg(sig));
    } else if (r.$2 == 135 && r.$3.length == 1) {
      final code = r.$3[0];
      setState(() { _unlockBusy = false; _unlocking = code == 0; _unlockNote = code == 0 ? null : deskUnlockReason(code); });
      if (code != 0 && _keysFocus.hasFocus) _keysFocus.unfocus();
      if (code == 0) {
        _autoKeyboard = true;
        _keysFocus.requestFocus();
        SystemChannels.textInput.invokeMethod('TextInput.show');
        _showChrome();
      }
    }
  }

  /// A tap put the caret in a text box on the PC: show the keyboard, like Chrome Remote Desktop.
  /// A tap elsewhere puts it away again, but only if it was opened this way.
  void _textFocus(bool text) {
    if (text) {
      if (!_keysFocus.hasFocus) { _autoKeyboard = true; _keysFocus.requestFocus(); }
      SystemChannels.textInput.invokeMethod('TextInput.show');
      _showChrome();
    } else if (_autoKeyboard && _keysFocus.hasFocus) {
      _autoKeyboard = false;
      _keysFocus.unfocus();
    }
  }

  /// The PC's pointer shape as an image (RGBA from the PC, at most 128x128).
  Future<void> _loadCursor(DeskSession s) async {
    final b = await s.native.cursorShape();
    if (b.length < 8) return;
    final d = ByteData.sublistView(b);
    final w = d.getUint16(0, Endian.little), h = d.getUint16(2, Endian.little);
    final hx = d.getUint16(4, Endian.little), hy = d.getUint16(6, Endian.little);
    if (w == 0 || h == 0 || w > 128 || h > 128 || b.length != 8 + w * h * 4) return;
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(Uint8List.sublistView(b, 8), w, h, ui.PixelFormat.rgba8888, done.complete);
    final img = await done.future;
    debugPrint('desk cursor shape ${w}x$h hotspot $hx,$hy');
    if (!mounted || _session != s) { img.dispose(); return; }
    setState(() {
      _cursorImage?.dispose();
      _cursorImage = img;
      _cursorHotX = hx;
      _cursorHotY = hy;
    });
  }

  /// Display pixels to picture pixels: the real display width (the stream may be scaled down).
  double _cursorScale(Rect shown) {
    DeskDisplay? cur;
    for (final d in _displays) {
      if (d.index == _currentDisplay) cur = d;
    }
    final w = (cur?.width ?? (_state['width'] as num?)?.toInt() ?? 0).toDouble();
    final img = _cursorImage;
    final scale = w > 0 ? shown.width / w : 1.0;
    // Never smaller than about 18 logical pixels tall, so it stays visible on a phone.
    return img == null ? scale : (scale * img.height < 18 ? 18 / img.height : scale);
  }

  void _readDisplays(String json) {
    _displaysJson = json;
    try {
      final v = jsonDecode(json) as Map<String, dynamic>;
      _currentDisplay = (v['current'] as num).toInt();
      _displays = [
        for (final d in (v['displays'] as List).cast<Map<String, dynamic>>())
          DeskDisplay((d['i'] as num).toInt(), (d['w'] as num).toInt(), (d['h'] as num).toInt(), d['primary'] == true),
      ];
    } catch (_) {}
  }

  // ---- input ----

  int _sent = 0;
  void _send(int channel, List<int> data) {
    final s = _session;
    if (s == null || !_control) {
      if (_sent++ < 3) debugPrint('desk input not sent: session ${s != null}, control $_control');
      return;
    }
    if (_switchingTo != null && (data.first == 1 || data.first == 3 || (data.first == 2 && data[2] == 1))) return;
    if (_sent++ < 3) debugPrint('desk input: channel $channel type ${data.first}');
    s.native.send(channel, data is Uint8List ? data : Uint8List.fromList(data)).then((r) {
      // The PC could not keep up: everything held was released there.
      if (r == -2 && mounted) setState(() { _held.clear(); _dragging = false; });
    }).catchError((e) { debugPrint('desk send failed: $e'); });
  }

  void _moveBy(Offset delta, Rect video) {
    if (video.width <= 0) return;
    // Trackpad: a little faster than the finger, more for quick strokes.
    final speed = delta.distance > 12 ? 2.2 : 1.4;
    _px = (_px + delta.dx * speed / video.width).clamp(0.0, 1.0);
    _py = (_py + delta.dy * speed / video.height).clamp(0.0, 1.0);
    _lastLocal = DateTime.now();
    if (DateTime.now().difference(_lastMoveSent) >= const Duration(milliseconds: 8)) {
      _lastMoveSent = DateTime.now();
      _send(deskMove, deskMoveMsg(_px, _py, ++_seq));
    }
    setState(() {});
  }

  void _click(int button) {
    HapticFeedback.selectionClick();
    _send(deskCtl, deskButtonMsg(button, true, _px, _py, ++_seq));
    _send(deskCtl, deskButtonMsg(button, false, _px, _py, ++_seq));
    _liftModifiers();
  }

  void _key(int vk) {
    _send(deskCtl, deskKeyMsg(vk, true));
    _send(deskCtl, deskKeyMsg(vk, false));
    _liftModifiers();
  }

  /// Ctrl, Alt, Win, Shift stay down until the next key, click or character.
  void _toggleModifier(int vk) {
    HapticFeedback.selectionClick();
    setState(() {
      if (_held.remove(vk)) {
        _send(deskCtl, deskKeyMsg(vk, false));
      } else {
        _held.add(vk);
        _send(deskCtl, deskKeyMsg(vk, true));
      }
    });
  }

  void _liftModifiers() {
    if (_held.isEmpty) return;
    for (final vk in _held) {
      _send(deskCtl, deskKeyMsg(vk, false));
    }
    setState(_held.clear);
  }

  /// The hidden text field: what the system keyboard typed since the last change.
  void _typed(String v) {
    if (v.length < _sentinel.length) {
      _key(Vk.back);
    } else if (v.length > _sentinel.length) {
      final added = v.substring(_sentinel.length);
      // Whole characters (emoji and other non-BMP ones stay intact; Codex round 12, item 6).
      for (final ch in added.runes.map(String.fromCharCode)) {
        if (ch == '\n') {
          _key(Vk.enter);
        } else if ((_held.isNotEmpty || (_unlocking && RegExp(r'[0-9]').hasMatch(ch))) && Vk.ofChar(ch) != null) {
          // A PIN box takes digits as keys.
          _key(Vk.ofChar(ch)!);
        } else {
          for (final m in deskTextMsgs(ch)) {
            _send(deskCtl, m);
          }
          _liftModifiers();
        }
      }
    }
    _keys.value = const TextEditingValue(text: _sentinel, selection: TextSelection.collapsed(offset: _sentinel.length));
  }

  void _pickDisplay() {
    if (_displays.length < 2) return;
    showModalBottomSheet<void>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (final d in _displays)
            ListTile(
              leading: Icon(d.index == _currentDisplay ? Icons.radio_button_checked : Icons.radio_button_off),
              title: Text('Display ${d.index + 1}${d.primary ? ' (main)' : ''}'),
              subtitle: Text('${d.width}×${d.height}'),
              onTap: () {
                Navigator.pop(c);
                final s = _session;
                if (s != null && d.index != _currentDisplay) {
                  _switchingTo = d.index;
                  _switchAt = DateTime.now();
                  s.native.send(deskCtl, deskDisplayMsg(d.index)).catchError((_) => -1);
                }
              },
            ),
        ]),
      ),
    );
  }

  // ---- layout ----

  Rect _videoRect(Size box) {
    final w = (_state['width'] as num?)?.toDouble() ?? 0, h = (_state['height'] as num?)?.toDouble() ?? 0;
    final ar = w > 0 && h > 0 ? w / h : 16 / 9;
    var vw = box.width, vh = box.width / ar;
    if (vh > box.height) { vh = box.height; vw = vh * ar; }
    return Rect.fromLTWH((box.width - vw) / 2, (box.height - vh) / 2, vw, vh);
  }

  // ---- gestures ----
  // Touch (default, like Chrome Remote Desktop's touch mode): tap clicks where the finger is, one
  // finger scrolls the PC like scrolling on a phone, two fingers zoom and pan the picture, press and
  // hold then move drags (select text, move windows), press and hold then lift right-clicks.
  // Trackpad (toolbar): one finger moves a pointer, tap clicks at the pointer.

  final _view = DeskView();
  bool _direct = true;
  /// Two fingers decide once per gesture: 1 zoom/pan, 2 scroll.
  int _twoMode = 0;
  double _twoTravel = 0, _startZoom = 1, _scrollAccX = 0;
  Offset _downPos = Offset.zero;
  bool _scrolling = false;
  // Touch mode press-and-hold: where it started and whether it became a drag.
  Offset? _holdAt;
  bool _holdDragging = false;

  bool get _isDirect => _direct;

  void _setPointer(Offset p) {
    _px = p.dx;
    _py = p.dy;
    _lastLocal = DateTime.now();
  }

  void _sendMove({bool force = false}) {
    if (force || DateTime.now().difference(_lastMoveSent) >= const Duration(milliseconds: 8)) {
      _lastMoveSent = DateTime.now();
      _send(deskMove, deskMoveMsg(_px, _py, ++_seq));
    }
  }

  /// Touch mode scrolling: follows the finger at the picture's scale, one axis per swipe, with
  /// momentum after a flick (desk_scroll.dart).
  late final _scroller = DeskScroller((dx, dy) => _send(deskCtl, deskWheelMsg(dx, dy)));
  Timer? _flingTimer;

  int get _displayWidth {
    for (final d in _displays) { if (d.index == _currentDisplay) return d.width; }
    return (_state['width'] as num?)?.toInt() ?? 0;
  }

  void _startFling() {
    _flingTimer?.cancel();
    final clock = Stopwatch()..start();
    var last = 0;
    _flingTimer = Timer.periodic(const Duration(milliseconds: 16), (t) {
      final now = clock.elapsedMicroseconds;
      final dt = (now - last) / 1e6;
      last = now;
      if (!mounted || !_scroller.tick(dt)) t.cancel();
    });
  }

  void _stopFling() {
    _flingTimer?.cancel();
    _scroller.stop();
  }

  /// Trackpad two-finger scrolling: one wheel unit (a quarter notch) per 6 px.
  void _scrollBy(Offset delta) {
    _scrollAcc += delta.dy;
    _scrollAccX += delta.dx;
    final dy = (_scrollAcc / 6).truncate(), dx = (_scrollAccX / 6).truncate();
    if (dy == 0 && dx == 0) return;
    _scrollAcc -= dy * 6;
    _scrollAccX -= dx * 6;
    // Finger down = content down = wheel up (positive); finger left = content left = wheel right.
    _send(deskCtl, deskWheelMsg(-dx, dy));
  }

  // ---- toolbar: hides itself, a small button brings it back ----

  Timer? _hideTimer;

  void _showChrome() {
    _hideTimer?.cancel();
    if (!_chrome) setState(() => _chrome = true);
    _hideTimer = Timer(const Duration(seconds: 4), () {
      // Stays while typing or while a modifier is held.
      if (!mounted) return;
      if (_keysFocus.hasFocus || _held.isNotEmpty) return _showChrome();
      setState(() => _chrome = false);
    });
  }

  void _hideChrome() {
    _hideTimer?.cancel();
    if (_chrome) setState(() => _chrome = false);
  }

  Widget _surface(Size box) {
    final base = _videoRect(box);
    final r = _view.shown(base);
    final video = Stack(children: [
      if (_texture != null) Positioned.fromRect(rect: r, child: Texture(textureId: _texture!, filterQuality: FilterQuality.medium)),
      // The pointer only in trackpad mode; in touch mode the finger is the pointer.
      if (_control && !_isDirect && _stage == DeskStage.live)
        if (_cursorImage case final img?)
          Positioned(
            left: r.left + _px * r.width - _cursorHotX * _cursorScale(r),
            top: r.top + _py * r.height - _cursorHotY * _cursorScale(r),
            width: img.width * _cursorScale(r),
            height: img.height * _cursorScale(r),
            child: IgnorePointer(child: RawImage(image: img, fit: BoxFit.fill, filterQuality: FilterQuality.medium)),
          )
        else
          Positioned(left: r.left + _px * r.width - 2, top: r.top + _py * r.height - 2, child: const IgnorePointer(child: _Cursor())),
    ]);
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) {
        _pointers++;
        _stopFling();
        if (_pointers == 1) _downPos = e.localPosition;
        if (_pointers == 2) { _twoDownAt = DateTime.now(); _twoMoved = false; }
      },
      onPointerUp: (_) {
        // Two fingers tapped together, without zooming or scrolling: right click.
        if (_control && _pointers == 2 && !_twoMoved && _twoDownAt != null && DateTime.now().difference(_twoDownAt!) < const Duration(milliseconds: 300)) {
          _twoDownAt = null;
          if (_isDirect) { final p = _view.toDisplay(_downPos, base); if (p != null) _setPointer(p); }
          _click(1);
        }
        _pointers = (_pointers - 1).clamp(0, 10);
      },
      onPointerCancel: (_) {
        _pointers = (_pointers - 1).clamp(0, 10);
        // A gesture the system took away must not leave a button held on the PC (round 12, item 5).
        if (_dragging || _holdDragging) { _dragging = false; _holdDragging = false; _send(deskCtl, deskReleaseMsg); }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapUp: (d) {
          if (!_control) return _chrome ? _hideChrome() : _showChrome();
          if (_isDirect) {
            final p = _view.toDisplay(d.localPosition, base);
            if (p == null) return;
            _setPointer(p);
          }
          _click(0);
        },
        onLongPressStart: (d) {
          if (!_control) return;
          HapticFeedback.mediumImpact();
          if (_isDirect) {
            _holdAt = _view.toDisplay(d.localPosition, base);
            _holdDragging = false;
            return;
          }
          _dragging = true;
          _send(deskCtl, deskButtonMsg(0, true, _px, _py, ++_seq));
        },
        onLongPressCancel: () {
          if (_dragging) { _dragging = false; _send(deskCtl, deskReleaseMsg); }
          if (_holdDragging) { _holdDragging = false; _send(deskCtl, deskReleaseMsg); }
          _holdAt = null;
        },
        onLongPressMoveUpdate: (d) {
          if (!_control) return;
          if (_isDirect) {
            // Held, then moved: a drag with the left button from where the finger went down.
            final start = _holdAt;
            if (start == null) return;
            if (!_holdDragging) {
              if (d.localOffsetFromOrigin.distance < 8) return;
              _setPointer(start);
              _holdDragging = true;
              _send(deskCtl, deskButtonMsg(0, true, _px, _py, ++_seq));
            }
            final p = _view.toDisplay(d.localPosition, base);
            if (p != null) { _setPointer(p); _sendMove(); }
            return;
          }
          _moveBy(d.localOffsetFromOrigin - _dragFrom, r);
          _dragFrom = d.localOffsetFromOrigin;
          setState(() => _view.keepVisible(_px, _py, base, box));
        },
        onLongPressEnd: (_) {
          _dragFrom = Offset.zero;
          if (_isDirect) {
            final start = _holdAt;
            _holdAt = null;
            if (_holdDragging) {
              _holdDragging = false;
              _send(deskCtl, deskButtonMsg(0, false, _px, _py, ++_seq));
            } else if (_control && start != null) {
              // Held and lifted without moving: right click there.
              _setPointer(start);
              _click(1);
            }
            return;
          }
          if (!_dragging) return;
          _dragging = false;
          _send(deskCtl, deskButtonMsg(0, false, _px, _py, ++_seq));
        },
        onScaleStart: (_) {
          _scrollAcc = 0;
          _scrollAccX = 0;
          _twoMode = 0;
          _twoTravel = 0;
          _scrolling = false;
          _startZoom = _view.zoom;
        },
        onScaleUpdate: (d) {
          if (d.pointerCount >= 2) {
            _twoMoved = _twoMoved || d.focalPointDelta.distance > 2;
            if (_twoMode == 0) {
              _twoTravel += d.focalPointDelta.distance;
              if ((d.scale - 1).abs() > 0.08) {
                _twoMode = 1;
              } else if (_twoTravel > 12) {
                // Touch mode: two fingers always zoom and pan. Trackpad: they scroll the PC.
                _twoMode = _control && !_isDirect ? 2 : 1;
              }
            }
            if (_twoMode == 1) {
              setState(() {
                _view.zoomAt(_startZoom * d.scale, d.localFocalPoint, base, box);
                _view.panBy(d.focalPointDelta, base, box);
              });
            } else if (_twoMode == 2) {
              _scrollBy(Offset(0, d.focalPointDelta.dy));
            }
            return;
          }
          if (!_control) {
            // Viewing: one finger pans a zoomed picture.
            if (_view.zoomed) setState(() => _view.panBy(d.focalPointDelta, base, box));
            return;
          }
          if (_isDirect) {
            // One finger scrolls what is under it, like on a phone: the PC pointer goes there first.
            if (!_scrolling) {
              final p = _view.toDisplay(_downPos, base);
              if (p == null) return;
              _setPointer(p);
              _sendMove(force: true);
              _scrolling = true;
              _scroller.start(r.width, _displayWidth);
              // Count the movement the gesture needed before it was recognised.
              _scroller.drag(d.localFocalPoint - _downPos);
              return;
            }
            _scroller.drag(d.focalPointDelta);
            return;
          }
          // Trackpad: relative to the picture as drawn, so zooming in gives finer control.
          _moveBy(d.focalPointDelta, r);
          setState(() => _view.keepVisible(_px, _py, base, box));
        },
        onScaleEnd: (d) {
          if (_scrolling && _isDirect && _scroller.release(d.velocity.pixelsPerSecond)) _startFling();
          _scrolling = false;
        },
        child: video,
      ),
    );
  }
  Offset _dragFrom = Offset.zero;

  @override
  Widget build(BuildContext context) {
    final d = _device;
    final name = d?.name ?? 'PC';
    final path = switch (_state['path']) { 'lan' => 'LAN', 'p2p' => 'P2P', 'relay' => 'Relay', _ => '…' };
    final live = _stage == DeskStage.live;
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    final display = _displays.length > 1 ? ' · ${_currentDisplay + 1}/${_displays.length}' : '';
    return Scaffold(
      backgroundColor: Colors.black,
      resizeToAvoidBottomInset: false,
      body: Stack(children: [
        Positioned.fill(child: LayoutBuilder(builder: (_, c) {
          final box = c.biggest;
          // The keyboard covers the lower part: lift the picture so the tapped text box stays visible.
          final r = _view.shown(_videoRect(box));
          _lift = _control && live ? DeskView.keyboardLift(pointerY: r.top + _py * r.height, boxHeight: box.height,
              inset: inset, bar: _chrome ? 64 : 0, current: _lift) : 0;
          return Transform.translate(offset: Offset(0, -_lift), child: _surface(box));
        })),
        // The system keyboard types here; it is never shown.
        Positioned(left: 0, top: 0, width: 1, height: 1, child: Opacity(opacity: 0, child: TextField(
          controller: _keys, focusNode: _keysFocus, autocorrect: false, enableSuggestions: false,
          // On the lock screen: a password keyboard that learns nothing; Enter submits.
          keyboardType: _unlocking ? TextInputType.text : TextInputType.multiline, maxLines: _unlocking ? 1 : null,
          obscureText: _unlocking, enableIMEPersonalizedLearning: !_unlocking, onChanged: _typed,
          onSubmitted: _unlocking ? (_) => _key(Vk.enter) : null, onEditingComplete: _unlocking ? () {} : null,
        ))),
        // Locked PC or administrator prompt: Windows shows neither to an ordinary app (black picture,
        // input ignored), so say so instead of leaving a black screen (docs/remote-desktop/14).
        if (live && ((_state['pcState'] as num?)?.toInt() ?? 0) != 0 && !(_unlocking && (_state['pcState'] as num?)?.toInt() == 1))
          Center(child: _Blocked(name: name, secure: (_state['pcState'] as num?)?.toInt() == 2, onClose: () => context.pop(),
              onUnlock: _control && (_state['pcState'] as num?)?.toInt() == 1 ? _askUnlock : null, busy: _unlockBusy, note: _unlockNote)),
        if (!live) Center(child: _Status(name: name, stage: _stage, error: _error, onRetry: _open, onClose: () => context.pop())),
        if (live && _chrome) ...[
          SafeArea(child: Align(alignment: Alignment.topLeft, child: Padding(padding: const EdgeInsets.all(12), child: _Chip(
            text: '$name · ${_control ? 'Control' : 'View only'} · $path · ${_fps.round()} fps$display',
            note: _control ? 'Approvals stay on the PC while you control it' : _note,
          )))),
          // Any touch on the toolbar keeps it up a little longer.
          // Above the phone's keyboard when it is up.
          SafeArea(child: Align(alignment: Alignment.bottomCenter, child: Listener(onPointerDown: (_) => _showChrome(), child: Padding(padding: EdgeInsets.only(bottom: 8 + inset, left: 8, right: 8), child: _Toolbar(
            control: _control,
            held: _held,
            displays: _displays.length,
            onKeyboard: () { _autoKeyboard = false; if (_keysFocus.hasFocus) { _keysFocus.unfocus(); } else { _keysFocus.requestFocus(); SystemChannels.textInput.invokeMethod('TextInput.show'); } },
            onKey: _key,
            onModifier: _toggleModifier,
            onDisplay: _pickDisplay,
            onClose: () => context.pop(),
            direct: _isDirect,
            onTouchMode: () => setState(() => _direct = !_direct),
            zoomed: _view.zoomed,
            onFit: () => setState(_view.reset),
            onHide: _hideChrome,
          ))))),
        ],
        // Hidden toolbar: one small button in the corner brings it back.
        if (live && !_chrome)
          SafeArea(child: Align(alignment: Alignment.bottomRight, child: Padding(padding: EdgeInsets.fromLTRB(12, 12, 12, 12 + inset), child: Material(
            color: const Color(0x991E1E22),
            shape: const CircleBorder(side: BorderSide(color: Colors.white24)),
            child: IconButton(tooltip: 'Show toolbar', onPressed: _showChrome, icon: const Icon(Icons.more_horiz_rounded, color: Colors.white)),
          )))),
      ]),
    );
  }
}

/// A small arrow where the PC's pointer is.
class _Cursor extends StatelessWidget {
  const _Cursor();
  @override
  Widget build(BuildContext context) => CustomPaint(size: const Size(18, 24), painter: _ArrowPainter());
}

class _ArrowPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final p = Path()..moveTo(0, 0)..lineTo(0, 18)..lineTo(5, 13.5)..lineTo(8.5, 21)..lineTo(11.5, 19.6)..lineTo(8, 12.4)..lineTo(14, 12.4)..close();
    canvas.drawPath(p, Paint()..color = Colors.white);
    canvas.drawPath(p, Paint()..color = Colors.black..style = PaintingStyle.stroke..strokeWidth = 1.2);
  }
  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _Chip extends StatelessWidget {
  const _Chip({required this.text, this.note});
  final String text;
  final String? note;
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(color: const Color(0xCC1E1E22), borderRadius: BorderRadius.circular(16), border: Border.all(color: Colors.white12)),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            Container(width: 8, height: 8, decoration: const BoxDecoration(color: Color(0xFF3DDC84), shape: BoxShape.circle)),
            const SizedBox(width: 8),
            Text(text, style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w500)),
          ]),
          if (note != null) Padding(padding: const EdgeInsets.only(top: 2), child: Text(note!, style: const TextStyle(color: Colors.white60, fontSize: 11))),
        ]),
      );
}

/// Key bar (mockup 5): keyboard, special keys, sticky modifiers, display, disconnect.
class _Toolbar extends StatelessWidget {
  const _Toolbar({required this.control, required this.held, required this.displays, required this.onKeyboard, required this.onKey,
      required this.onModifier, required this.onDisplay, required this.onClose, required this.direct, required this.onTouchMode,
      required this.zoomed, required this.onFit, required this.onHide});
  final bool control, direct, zoomed;
  final VoidCallback onTouchMode, onFit, onHide;
  final Set<int> held;
  final int displays;
  final VoidCallback onKeyboard, onDisplay, onClose;
  final void Function(int) onKey, onModifier;
  @override
  Widget build(BuildContext context) {
    Widget key(String label, VoidCallback onTap, {bool on = false, IconData? icon}) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Material(
            color: on ? Colors.white : const Color(0xFF2A2A30),
            borderRadius: BorderRadius.circular(10),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: onTap,
              child: Container(
                constraints: const BoxConstraints(minWidth: 44, minHeight: 40),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                alignment: Alignment.center,
                child: icon != null
                    ? Icon(icon, size: 20, color: on ? Colors.black : Colors.white)
                    : Text(label, style: TextStyle(color: on ? Colors.black : Colors.white, fontWeight: FontWeight.w600, fontSize: 13)),
              ),
            ),
          ),
        );
    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(color: const Color(0xE01E1E22), borderRadius: BorderRadius.circular(16), border: Border.all(color: Colors.white12)),
      // A fixed height: the keys center their labels and would otherwise fill the whole screen.
      child: SizedBox(height: 44, child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (zoomed) key('', onFit, icon: Icons.fit_screen_rounded),
          if (control) ...[
            // Trackpad or direct touch (mockup 2: "Touch").
            key('', onTouchMode, icon: direct ? Icons.touch_app_rounded : Icons.mouse_rounded),
            key('', onKeyboard, icon: Icons.keyboard_rounded),
            key('Esc', () => onKey(Vk.esc)),
            key('Ctrl', () => onModifier(Vk.ctrl), on: held.contains(Vk.ctrl)),
            key('Alt', () => onModifier(Vk.alt), on: held.contains(Vk.alt)),
            key('Win', () => onModifier(Vk.win), on: held.contains(Vk.win)),
            key('Shift', () => onModifier(Vk.shift), on: held.contains(Vk.shift)),
            key('Tab', () => onKey(Vk.tab)),
            key('', () => onKey(Vk.left), icon: Icons.arrow_back_rounded),
            key('', () => onKey(Vk.up), icon: Icons.arrow_upward_rounded),
            key('', () => onKey(Vk.down), icon: Icons.arrow_downward_rounded),
            key('', () => onKey(Vk.right), icon: Icons.arrow_forward_rounded),
            key('PgUp', () => onKey(Vk.pageUp)),
            key('PgDn', () => onKey(Vk.pageDown)),
            key('Del', () => onKey(Vk.delete)),
          ],
          if (displays > 1) key('', onDisplay, icon: Icons.monitor_rounded),
          key('', onHide, icon: Icons.keyboard_arrow_down_rounded),
          Padding(
            padding: const EdgeInsets.only(left: 4),
            child: IconButton(tooltip: 'Disconnect', onPressed: onClose, icon: const Icon(Icons.close_rounded, color: Color(0xFFFF6B6B))),
          ),
        ]),
      )),
    );
  }
}

/// Opening (mockup 3's checklist) or why it stopped.
/// The PC is locked or shows an administrator prompt.
class _Blocked extends StatelessWidget {
  const _Blocked({required this.name, required this.secure, required this.onClose, this.onUnlock, this.busy = false, this.note});
  final String name;
  final bool secure;
  final VoidCallback onClose;
  /// Unlocking from the phone (docs/remote-desktop/17); null when this session cannot.
  final VoidCallback? onUnlock;
  final bool busy;
  final String? note;
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 380),
      child: Material(
        color: const Color(0xE61E1E22),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: Colors.white24)),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Icon(secure ? Icons.admin_panel_settings_rounded : Icons.lock_rounded, size: 40, color: const Color(0xFFFF9F43)),
            const SizedBox(height: 16),
            Text(secure ? '$name is asking for administrator permission' : '$name is locked',
                textAlign: TextAlign.center, style: t.titleLarge?.copyWith(color: Colors.white)),
            const SizedBox(height: 12),
            Text(
              secure
                  ? 'Windows keeps this prompt away from remote apps. Answer it at the PC; the screen comes back here on its own.'
                  : onUnlock != null
                      ? 'Unlock it from here with your Windows PIN or password, or at the PC.'
                      : 'Unlock it at the PC to continue; the screen comes back here on its own.',
              textAlign: TextAlign.center,
              style: t.bodyMedium?.copyWith(color: Colors.white70),
            ),
            if (note != null) ...[
              const SizedBox(height: 12),
              Text(note!, textAlign: TextAlign.center, style: t.bodySmall?.copyWith(color: const Color(0xFFFF9F43))),
            ],
            const SizedBox(height: 20),
            if (onUnlock != null) ...[
              FilledButton.icon(
                onPressed: busy ? null : onUnlock,
                icon: busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.lock_open_rounded),
                label: Text(busy ? 'Unlocking…' : 'Unlock from this phone'),
              ),
              const SizedBox(height: 8),
            ],
            OutlinedButton(onPressed: onClose, child: const Text('Close')),
          ]),
        ),
      ),
    );
  }
}

class _Status extends StatelessWidget {
  const _Status({required this.name, required this.stage, required this.error, required this.onRetry, required this.onClose});
  final String name;
  final DeskStage stage;
  final String? error;
  final VoidCallback onRetry, onClose;
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final failed = error != null;
    Widget step(String label, bool done, bool current) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(children: [
            Icon(done ? Icons.check_rounded : current ? Icons.circle : Icons.circle_outlined, size: done ? 18 : 12,
                color: done ? const Color(0xFF3DDC84) : current ? const Color(0xFFFF9F43) : Colors.white38),
            const SizedBox(width: 12),
            Flexible(child: Text(label, style: t.bodyMedium?.copyWith(color: done || current ? Colors.white : Colors.white54))),
          ]),
        );
    final i = stage.index;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 360),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Icon(failed ? Icons.desktop_access_disabled_rounded : Icons.desktop_windows_rounded, size: 40, color: failed ? const Color(0xFFFF6B6B) : const Color(0xFFFF9F43)),
          const SizedBox(height: 16),
          Text(failed ? 'Can\'t show $name' : 'Connecting to $name', textAlign: TextAlign.center, style: t.titleLarge?.copyWith(color: Colors.white)),
          const SizedBox(height: 16),
          if (failed)
            Text(error!, textAlign: TextAlign.center, style: t.bodyMedium?.copyWith(color: Colors.white70))
          else ...[
            step('Request sent, end-to-end encrypted', i > DeskStage.requesting.index, i <= DeskStage.requesting.index),
            step('PC answered and proved it is $name', i > DeskStage.waitingForPc.index, i == DeskStage.waitingForPc.index),
            step('Connecting (LAN · P2P · relay)', i > DeskStage.connecting.index, i == DeskStage.connecting.index),
          ],
          const SizedBox(height: 24),
          if (failed) FilledButton(onPressed: onRetry, child: const Text('Try again')),
          const SizedBox(height: 8),
          OutlinedButton(onPressed: onClose, child: Text(failed ? 'Close' : 'Cancel')),
        ]),
      ),
    );
  }
}
