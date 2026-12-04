// Remote desktop: opening a session from this phone (docs/remote-desktop/10, 12).
//
// Keys stay in Dart. Native code (Rust receiver + MediaCodec) only makes the
// offer and plays the stream; everything the PC sends is opened and checked
// here first: the sealed reply (openReply), then the binding of both SDPs and
// both pinned identities (verifyDeskAnswer). Only a verified answer goes to
// native code, whose WebRTC stack then refuses a DTLS certificate that does not
// match the answer's fingerprint.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpClient;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../../core/approvals.dart' show newCommandId;
import '../../core/e2ee/command_signer.dart';
import '../../core/e2ee/desk.dart';
import '../../core/e2ee/envelope.dart';
import '../../core/models.dart';
import '../../core/relay_clock.dart';

/// Built with `--dart-define=PYGG_DESK=1` (and the native library): the
/// internal trial. Release builds show nothing.
const deskEnabled = bool.fromEnvironment('PYGG_DESK') || String.fromEnvironment('PYGG_DESK') == '1';

class DeskFailure implements Exception {
  const DeskFailure(this.message, {this.code});
  final String message;
  /// The PC's signed reason, when it refused.
  final String? code;
  @override
  String toString() => message;
}

/// What the screen shows while opening.
enum DeskStage { preparing, requesting, waitingForPc, connecting, live, ended }

/// The native side (DeskPlugin.kt); replaceable in tests.
abstract class DeskNativeApi {
  Future<bool> available();
  Future<(int, String)> prepare({required String turn, bool relayOnly = false});
  Future<int> accept(int handle, String answer);
  Future<Map<String, Object?>> state();
  Future<void> stop(int handle);
  /// The PC's display list (JSON), '' until it arrives.
  Future<String> displays();
  /// Queues one message for the PC (deskCtl or deskMove). 0 queued; -2: the queue overflowed and was
  /// replaced by a release-all (forget what is held); -1 refused.
  Future<int> send(int channel, Uint8List data);
  /// The PC's pointer shape: width, height, hot x, hot y (u16 LE), then RGBA; empty until one arrived.
  Future<Uint8List> cursorShape();
  /// Unlocking the locked PC (docs/remote-desktop/17): sequence (u64 LE), then the newest challenge
  /// (134) or result (135) from the PC; empty until one arrived.
  Future<Uint8List> unlock() async => Uint8List(0);
}

class ChannelDeskNative implements DeskNativeApi {
  static const _ch = MethodChannel('vn.inviv.pyggsync/desk');
  @override
  Future<bool> available() async => await _ch.invokeMethod<bool>('available') ?? false;
  @override
  Future<(int, String)> prepare({required String turn, bool relayOnly = false}) async {
    final r = (await _ch.invokeMapMethod<String, Object?>('prepare', {'turn': turn, 'relayOnly': relayOnly}))!;
    return ((r['handle'] as num).toInt(), r['offer'] as String);
  }
  @override
  Future<int> accept(int handle, String answer) async => (await _ch.invokeMethod<int>('accept', {'handle': handle, 'answer': answer}))!;
  @override
  Future<Map<String, Object?>> state() async => (await _ch.invokeMapMethod<String, Object?>('state')) ?? const {};
  @override
  Future<void> stop(int handle) => _ch.invokeMethod('stop', {'handle': handle});
  @override
  Future<String> displays() async => await _ch.invokeMethod<String>('displays') ?? '';
  @override
  Future<int> send(int channel, Uint8List data) async => await _ch.invokeMethod<int>('send', {'channel': channel, 'data': data}) ?? -1;
  @override
  Future<Uint8List> cursorShape() async => await _ch.invokeMethod<Uint8List>('cursorShape') ?? Uint8List(0);
  @override
  Future<Uint8List> unlock() async => await _ch.invokeMethod<Uint8List>('unlock') ?? Uint8List(0);
}

/// An HTTP client whose idle connection to the relay stays open long enough to
/// be reused (Dart's default closes it after 15 s): each reuse saves a TLS
/// handshake, about two round trips to the relay.
http.Client warmRelayClient() => IOClient(HttpClient()..idleTimeout = const Duration(seconds: 90));

/// A short-lived TURN credential from the relay, as "host:port\nuser\npass"
/// for native code (UDP only for now), and when it expires (ms). Empty without one.
Future<(String, int)> fetchDeskTurn(http.Client client, RelayConfig config) async {
  try {
    final req = http.Request('POST', Uri.parse(config.url).replace(path: '/v1/turn'))
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer ${config.token}';
    final res = await http.Response.fromStream(await client.send(req).timeout(const Duration(seconds: 8)));
    if (res.statusCode != 200 || res.bodyBytes.length > 8192) return ('', 0);
    final v = jsonDecode(utf8.decode(res.bodyBytes));
    if (v is! Map) return ('', 0);
    final urls = v['urls'], user = v['username'], pass = v['password'], exp = v['expiresAt'];
    if (urls is! List || user is! String || pass is! String) return ('', 0);
    for (final u in urls) {
      if (u is! String || !u.startsWith('turn:')) continue;
      final rest = u.substring(5);
      final q = rest.indexOf('?');
      final hostPort = q < 0 ? rest : rest.substring(0, q);
      final query = q < 0 ? '' : rest.substring(q + 1);
      if (query.isEmpty || query == 'transport=udp') return ('$hostPort\n$user\n$pass', exp is int ? exp : 0);
    }
  } catch (_) {}
  return ('', 0);
}

/// An offer made before the tap, with the relay connection it warmed up.
class DeskPrepared {
  const DeskPrepared(this.handle, this.offer, this.client, this.at);
  final int handle;
  final String offer;
  final http.Client client;
  final DateTime at;
}

/// Prepares while the PC page is open (docs/remote-desktop/12, "prepare before
/// the tap"): TURN credential (kept for its hour; the relay allows 10 an hour),
/// sockets, STUN/TURN and the offer, plus a warm relay connection. Refreshed
/// every minute; stopping frees the TURN allocation. One PC at a time, like
/// the native receiver.
class DeskWarmup {
  DeskWarmup._();
  static final instance = DeskWarmup._();
  DeskNativeApi native = ChannelDeskNative();
  /// The native side's DTLS handshake timer starts when the offer is made (about 30 s): an older
  /// offer would fail at once, so prepared offers are short-lived and refreshed often.
  static const maxAge = Duration(seconds: 20);

  String? _deviceId;
  RelayConfig? _config;
  http.Client? _client;
  Timer? _timer;
  DeskPrepared? _ready;
  Future<void>? _busy;
  String _turn = '';
  int _turnExp = 0;

  /// The kept TURN credential, or a new one (also kept): the relay allows 10 an hour.
  Future<String> turn(http.Client client, RelayConfig config) async {
    if (_turnExp - DateTime.now().millisecondsSinceEpoch < 10 * 60000) {
      final (t, exp) = await fetchDeskTurn(client, config);
      _turn = t;
      _turnExp = exp;
    }
    return _turn;
  }

  void start(RelayConfig config, String deviceId) {
    if (_deviceId == deviceId && _config?.url == config.url) return;
    stop();
    _deviceId = deviceId;
    _config = config;
    _client = warmRelayClient();
    _refresh();
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => _refresh());
  }

  void _refresh() {
    if (_busy != null) return;
    final client = _client, config = _config, device = _deviceId;
    if (client == null || config == null || device == null) return;
    _busy = () async {
      try {
        if (!await native.available()) return;
        final t = await turn(client, config);
        // Opens (or keeps) the relay connection the tap will use, even when the
        // TURN credential came from the cache and made no request.
        try {
          await client.get(Uri.parse(config.url).replace(path: '/health')).timeout(const Duration(seconds: 5));
        } catch (_) {}
        final (handle, offer) = await native.prepare(turn: t);
        // Stopped or moved to another PC meanwhile: let this one go.
        if (_deviceId != device || _client != client) {
          await native.stop(handle);
          return;
        }
        _ready = DeskPrepared(handle, offer, client, DateTime.now());
      } catch (_) {
        _ready = null;
      } finally {
        _busy = null;
      }
    }();
  }

  /// The prepared offer for [deviceId] if it is fresh; the warmup stops either way
  /// (the session owns the native receiver from here).
  Future<DeskPrepared?> take(String deviceId) async {
    if (_deviceId != deviceId) return null;
    await _busy;
    final r = _ready;
    _ready = null;
    _timer?.cancel();
    _timer = null;
    _deviceId = null;
    _config = null;
    final client = _client;
    _client = null;
    if (r == null || DateTime.now().difference(r.at) > maxAge) {
      if (r != null) await native.stop(r.handle);
      client?.close();
      return null;
    }
    return r;
  }

  /// Leaving the PC page: free the prepared allocation and connection.
  void stop([String? deviceId]) {
    if (deviceId != null && deviceId != _deviceId) return;
    _timer?.cancel();
    _timer = null;
    final r = _ready;
    _ready = null;
    if (r != null) native.stop(r.handle);
    _client?.close();
    _client = null;
    _deviceId = null;
    _config = null;
  }
}

/// One attempt to view [deviceId]'s screen. Not reusable: make a new one to retry.
class DeskSession {
  DeskSession({required this.config, required this.deviceId, required this.signer, DeskNativeApi? native, http.Client? client, int Function()? now, this.prepared, this.perm = 'view'})
      : native = native ?? ChannelDeskNative(),
        // One client for every relay call: a kept-alive connection saves a TLS handshake per call.
        _http = prepared?.client ?? client ?? warmRelayClient(),
        _now = now ?? RelayClock.nowMs;
  /// Offer and connection made before the tap, if any.
  final DeskPrepared? prepared;
  /// 'view' or 'control' (asked for; the PC grants at most what this phone was allowed).
  final String perm;
  /// What the PC granted, once the answer is verified.
  String? granted;
  final RelayConfig config;
  final String deviceId;
  final CommandSigner signer;
  final DeskNativeApi native;
  final http.Client _http;
  final int Function() _now;

  int? _handle;
  String? _sessionId;
  int? expiresAt;
  bool _closed = false;
  /// Milliseconds from [open]'s start to each stage, for the trial's measurements.
  final timings = <String, int>{};

  Uri _uri(String path) => Uri.parse(config.url).replace(path: path);

  Future<(int, Map<String, dynamic>)> _call(String method, String path, {Object? body, Duration timeout = const Duration(seconds: 8)}) async {
    final req = http.Request(method, _uri(path))
      ..followRedirects = false
      ..headers['Authorization'] = 'Bearer ${config.token}';
    if (body != null) {
      req.headers['Content-Type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    try {
      final res = await _http.send(req).timeout(timeout);
      RelayClock.observe(res.headers);
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in res.stream.timeout(timeout)) {
        if (bytes.length + chunk.length > 128 * 1024) throw const DeskFailure('Unexpected response from the relay.');
        bytes.add(chunk);
      }
      Map<String, dynamic> b = const {};
      try {
        final v = jsonDecode(utf8.decode(bytes.takeBytes()));
        if (v is Map<String, dynamic>) b = v;
      } catch (_) {}
      return (res.statusCode, b);
    } on DeskFailure {
      rethrow;
    } catch (_) {
      throw const DeskFailure('Could not reach the relay.');
    }
  }

  /// Runs every step up to a verified answer and starts playback. Returns the
  /// Flutter texture id. [onStage] follows progress.
  Future<int> open({void Function(DeskStage)? onStage}) async {
    final t0 = DateTime.now();
    void mark(String k) => timings[k] = DateTime.now().difference(t0).inMilliseconds;
    if (!await native.available()) throw const DeskFailure('This build of Pygg Sync cannot show a PC screen.');
    final pin = (await signer.pins.all())[deviceId];
    if (pin == null || pin.mode != 'required') throw const DeskFailure('Pair face to face with this PC first.');
    onStage?.call(DeskStage.preparing);
    final int handle;
    final String offer;
    final p = prepared;
    if (p != null) {
      // Made while the PC page was open: no TURN or gathering after the tap.
      (handle, offer) = (p.handle, p.offer);
      timings['prepared'] = 1;
    } else {
      final turn = await DeskWarmup.instance.turn(_http, config);
      mark('turn');
      try {
        (handle, offer) = await native.prepare(turn: turn);
      } on PlatformException catch (e) {
        throw DeskFailure('Could not prepare the connection (${e.message ?? e.code}).');
      }
    }
    _handle = handle;
    mark('offer');
    if (_closed) throw const DeskFailure('Closed.');
    // The PC applies the same reading; refuse to send what it would refuse.
    try {
      checkDeskSdp(offer, DeskSide.offer);
    } on DeskSdpError catch (e) {
      throw DeskFailure('This phone made an offer the PC would refuse (${e.reason}).');
    }
    onStage?.call(DeskStage.requesting);
    final commandId = newCommandId(), sessionId = newCommandId();
    _sessionId = sessionId;
    final Map<String, Object>? env;
    try {
      env = await signer.envelope(deviceId: deviceId, commandId: commandId, type: 'desk.open', lifetimeMs: deskOpenLifetimeMs - 5000,
          fields: {'sessionId': sessionId, 'perm': perm, 'offer': offer, 'client': {'name': 'pygg-mobile', 'proto': deskProto}});
    } on PresenceNotConfirmed {
      throw const DeskFailure('Not sent: confirm it\'s you with your fingerprint, face or screen lock.');
    } on PcNoLongerTrusts {
      throw const DeskFailure('This PC no longer trusts this phone. Pair face to face again.');
    }
    if (env == null) throw const DeskFailure('Pair face to face with this PC first.');
    final (status, res) = await _call('POST', '/v1/commands', body: env);
    if (status != 202) {
      throw DeskFailure(switch (res['error']) {
        'remote_desktop_off' => 'Remote Desktop is off on this PC, or the PC is offline.',
        'rate_limit' => 'Too many attempts. Wait a minute and try again.',
        'unknown_target' => 'This PC is not on your relay.',
        _ => 'The relay refused the request (${res['error'] ?? status}).',
      });
    }
    mark('sent');
    onStage?.call(DeskStage.waitingForPc);
    // The sealed answer, by long-poll, for at most 15 s (a relay can withhold it).
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    Map<String, dynamic>? sealed;
    while (sealed == null) {
      if (_closed) throw const DeskFailure('Closed.');
      if (DateTime.now().isAfter(deadline)) throw const DeskFailure('The PC did not answer. Check that Pygg Sync is running on it.');
      final (s, b) = await _call('GET', '/v1/desk/$commandId', timeout: const Duration(seconds: 14));
      if (s == 200) {
        sealed = b;
      } else if (s != 404) {
        throw DeskFailure('The relay could not deliver the PC\'s answer ($s).');
      }
    }
    mark('answer');
    final phone = await signer.keys.loadOrCreate();
    final Map<String, dynamic> body;
    try {
      body = await openReply(deviceId, pin.keys.ed25519, phone, sealed, commandId: commandId);
    } on EnvelopeError {
      throw const DeskFailure('Can\'t verify this PC\'s answer, so the session was not opened.');
    }
    final String answer;
    try {
      answer = await verifyDeskAnswer(deviceId: deviceId, pcEd25519: pin.keys.ed25519, phoneEd25519: (await phone.public()).ed25519,
          commandId: commandId, sessionId: sessionId, perm: perm, offer: offer, body: body, now: _now());
      granted = body['perm'] as String?;
    } on DeskRefused catch (e) {
      throw DeskFailure(switch (e.reason) {
        'disabled' => 'Remote Desktop is off on this PC. Turn it on in Pygg Sync on the PC.',
        'not_allowed' => perm == 'control'
            ? 'This phone may not control this PC.'
            : 'This phone is not allowed to view this PC. Allow it in Pygg Sync on the PC.',
        'busy' => 'Another phone is viewing this PC.',
        'expired' => 'The request expired. Check the time on this phone and try again.',
        _ => 'The PC could not start the session.',
      }, code: e.reason);
    } on DeskBadAnswer {
      throw const DeskFailure('Can\'t verify this PC\'s answer, so the session was not opened.');
    }
    expiresAt = body['expiresAt'] as int?;
    if (_closed) throw const DeskFailure('Closed.');
    onStage?.call(DeskStage.connecting);
    try {
      final texture = await native.accept(handle, answer);
      mark('accepted');
      // Stage times only (no keys, SDP or credentials), for the trial's measurements: adb logcat -s flutter
      debugPrint('desk timings $timings');
      return texture;
    } on PlatformException catch (e) {
      throw DeskFailure('Could not start the session (${e.message ?? e.code}).');
    }
  }

  /// Ends the session here and asks the PC to end it too (best effort; the PC
  /// also stops at the deadline and when the connection drops). Idempotent.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final h = _handle, s = _sessionId;
    if (h != null) {
      try {
        await native.stop(h);
      } catch (_) {}
    }
    if (s != null && h != null) {
      try {
        final id = newCommandId();
        final env = await signer.envelope(deviceId: deviceId, commandId: id, type: 'desk.close', fields: {'sessionId': s}, lifetimeMs: 20000);
        if (env != null) await _call('POST', '/v1/commands', body: env, timeout: const Duration(seconds: 4));
      } catch (_) {}
    }
    _http.close();
  }
}
