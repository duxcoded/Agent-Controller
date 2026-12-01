import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:dartssh2/dartssh2.dart';
import '../domain/endpoint.dart';
import 'host_key_verifier.dart';
import 'link_health.dart';
import 'sftp.dart';
import 'ssh_transport.dart';

/// [SshTransport] on dartssh2. Host key checking is always on; agent
/// forwarding and X11 are never requested.
class DartsshTransport implements SshTransport {
  DartsshTransport({
    this.connectTimeout = const Duration(seconds: 15),
    this.authTimeout = const Duration(seconds: 30),
    this.healthInterval = const Duration(seconds: 5),
    this.stallAfter = const Duration(seconds: 8),
    this.deadAfter = const Duration(seconds: 25),
  });
  final Duration connectTimeout, authTimeout;
  /// Ping cadence and limits (see [HealthMonitor]).
  final Duration healthInterval, stallAfter, deadAfter;
  SSHClient? _client;
  HealthMonitor? _monitor;
  final _health = ValueNotifier(const LinkHealth());
  bool _lostNoReply = false;

  @override
  ValueListenable<LinkHealth> get health => _health;
  @override
  bool get lostNoReply => _lostNoReply;
  @override
  void checkNow() => _monitor?.checkNow();

  /// dartssh2's defaults with two changes, both measured (S0, loopback,
  /// 10 MB): AES-GCM runs at ~0.7 MB/s in pure Dart while ChaCha20-Poly1305
  /// gives ~18 MB/s and AES-CTR + ETM ~14 MB/s, so GCM moves to the end as a
  /// fallback; and HMAC-SHA1 is dropped. No CBC, no SHA-1 key exchange.
  static const algorithms = SSHAlgorithms(
    cipher: [
      SSHCipherType.chacha20poly1305,
      SSHCipherType.aes256ctr,
      SSHCipherType.aes128ctr,
      SSHCipherType.aes256gcm,
      SSHCipherType.aes128gcm,
    ],
    mac: [
      SSHMacType.hmacSha256Etm,
      SSHMacType.hmacSha512Etm,
      SSHMacType.hmacSha256,
      SSHMacType.hmacSha512,
    ],
  );

  @override
  Future<void> connect(HostEndpoint endpoint, SshAuth auth, HostKeyVerifier verifier) async {
    if (_client != null) throw StateError('Already connected');
    final SSHSocket socket;
    try {
      socket = _QuietSocket(await SSHSocket.connect(endpoint.host, endpoint.port, timeout: connectTimeout));
      // A dropped network makes the last writes fail after we have already
      // given up on this socket; those errors are expected, not crashes.
      unawaited(socket.done.catchError((Object _) {}));
      unawaited(socket.sink.done.catchError((Object _) {}));
    } on TimeoutException {
      throw const SshError(SshFailure.timeout);
    } on SocketException catch (e) {
      throw SshError(SshFailure.network, e.osError?.message);
    }

    List<SSHKeyPair>? identities;
    if (auth is PrivateKeyAuth) {
      try {
        identities = SSHKeyPair.fromPem(auth.pem, auth.passphrase);
      } catch (_) {
        socket.destroy();
        // Wrong passphrase or unsupported format; the library's text may
        // echo key material, so it is not kept.
        throw const SshError(SshFailure.badKey);
      }
    }

    // Our own handshake deadline, paused while the user reads the host key
    // prompt: dartssh2's handshakeTimeout counts that time too and would cut
    // the connection while someone is still comparing fingerprints. The
    // server's own LoginGraceTime (OpenSSH default 120 s) still applies.
    SSHClient? client;
    var timedOut = false;
    Timer? deadline;
    void arm() => deadline = Timer(connectTimeout, () {
          timedOut = true;
          _quietClose(client);
        });
    Future<bool> verify(String type, Uint8List fingerprint) async {
      deadline?.cancel();
      try {
        return await verifier.call(type, fingerprint);
      } finally {
        if (!timedOut) arm();
      }
    }

    arm();
    client = SSHClient(
      socket,
      algorithms: algorithms,
      username: auth.username,
      onVerifyHostKey: verify,
      identities: identities,
      onPasswordRequest: auth is PasswordAuth ? () => auth.password : null,
      authTimeout: authTimeout,
      // Our own monitor instead: dartssh2's keepalive never times out.
      keepAliveInterval: null,
    );
    _client = client;
    unawaited(client.done.catchError((Object _) {}));
    try {
      await client.authenticated;
      deadline?.cancel();
      final monitor = HealthMonitor(
        ping: client.ping,
        onDead: () {
          _lostNoReply = true;
          _quietClose(client);
        },
        interval: healthInterval,
        stallAfter: stallAfter,
        deadAfter: deadAfter,
      );
      _monitor = monitor;
      monitor.health.addListener(() => _health.value = monitor.health.value);
      monitor.start();
    } catch (e) {
      deadline?.cancel();
      _quietClose(client);
      _client = null;
      if (timedOut) throw const SshError(SshFailure.timeout);
      throw _classify(e, verifier);
    }
  }

  SshError _classify(Object e, HostKeyVerifier verifier) {
    switch (verifier.refusal) {
      case HostKeyRefusal.changed:
        return const SshError(SshFailure.hostKeyChanged);
      case HostKeyRefusal.damagedStore:
        return const SshError(SshFailure.hostKeyStoreDamaged);
      case HostKeyRefusal.declined:
      case HostKeyRefusal.malformed:
        return const SshError(SshFailure.hostKeyUnknownDeclined);
      case null:
        break;
    }
    if (e is SSHAuthError) return const SshError(SshFailure.authRejected);
    if (e is TimeoutException) return const SshError(SshFailure.timeout);
    if (e is SSHHostkeyError) return const SshError(SshFailure.hostKeyChanged);
    if (e is SocketException) return SshError(SshFailure.network, e.osError?.message);
    return SshError(SshFailure.closed, e.runtimeType.toString());
  }

  @override
  Future<PtyChannel> openPty({required int cols, required int rows, String term = 'xterm-256color', String? command}) async {
    final client = _client;
    if (client == null) throw StateError('Not connected');
    final pty = SSHPtyConfig(type: term, width: cols, height: rows);
    final session = command == null ? await client.shell(pty: pty) : await client.execute(command, pty: pty);
    return _DartsshPty(session);
  }

  static const _execCap = 256 * 1024;

  @override
  Future<ExecResult> exec(String command, {Duration timeout = const Duration(seconds: 15)}) async {
    final client = _client;
    if (client == null) throw StateError('Not connected');
    final session = await client.execute(command);
    final out = BytesBuilder(copy: false), err = BytesBuilder(copy: false);
    void take(BytesBuilder b, Uint8List d) {
      if (b.length < _execCap) b.add(d.length + b.length > _execCap ? d.sublist(0, _execCap - b.length) : d);
    }

    final a = session.stdout.listen((d) => take(out, d)).asFuture<void>();
    final b = session.stderr.listen((d) => take(err, d)).asFuture<void>();
    try {
      await Future.wait([a, b, session.done]).timeout(timeout);
    } on TimeoutException {
      session.close();
      rethrow;
    }
    return ExecResult(session.exitCode, utf8.decode(out.takeBytes(), allowMalformed: true), utf8.decode(err.takeBytes(), allowMalformed: true));
  }

  @override
  Future<ExecStream> stream(String command) async {
    final client = _client;
    if (client == null) throw StateError('Not connected');
    // In a PTY: closing the channel then hangs up the command (SIGHUP). Without
    // one, a closed channel leaves e.g. `tail -F` running on the host forever.
    // stderr arrives merged into stdout.
    return _DartsshExecStream(await client.execute(command, pty: const SSHPtyConfig(type: 'dumb', width: 400, height: 50)));
  }

  @override
  Future<RemoteFs> sftp() async {
    final client = _client;
    if (client == null) throw StateError('Not connected');
    try {
      return DartsshFs(await client.sftp());
    } catch (_) {
      throw const SftpFailure('This server does not offer SFTP.');
    }
  }

  @override
  Future<void> get done => _client?.done ?? Future.value();

  @override
  void close() {
    _monitor?.stop();
    _monitor = null;
    _quietClose(_client);
    _client = null;
  }
}

/// A socket whose teardown never raises: on a dead network the last write,
/// flush or close fails after the connection is already given up, and
/// dartssh2 does not await all of those (an SFTP transfer cut mid-way
/// surfaced "Write failed" as an uncaught error). Data and the end of the
/// stream still reach dartssh2 unchanged.
class _QuietSocket implements SSHSocket {
  _QuietSocket(this._s);
  final SSHSocket _s;
  @override
  Stream<Uint8List> get stream => _s.stream;
  @override
  StreamSink<List<int>> get sink => _s.sink;
  @override
  Future<void> get done => _s.done;
  @override
  Future<void> close() => _s.close().catchError((Object _) {});
  @override
  void destroy() => _s.destroy();
  @override
  Future<void> flush() => _s.flush().catchError((Object _) {});
}

/// Closing a connection whose network is gone fails its last write; that is
/// expected and must not surface as an uncaught error.
void _quietClose(SSHClient? c) {
  if (c == null) return;
  unawaited(c.close().catchError((Object _) {}));
}

class _DartsshExecStream implements ExecStream {
  _DartsshExecStream(this._s);
  final SSHSession _s;
  @override
  Stream<Uint8List> get stdout => _s.stdout;
  @override
  Stream<Uint8List> get stderr => _s.stderr;
  @override
  Future<int?> get exitCode => _s.done.then((_) => _s.exitCode).catchError((Object _) => null);
  @override
  void close() {
    // Ask the host to stop it (SSH "signal" request), then close the channel
    // (which also hangs up its PTY). Either alone is not enough everywhere.
    try {
      _s.kill(SSHSignal.TERM);
    } catch (_) {}
    _s.close();
  }
}

class _DartsshPty implements PtyChannel {
  _DartsshPty(this._session);
  final SSHSession _session;
  @override
  Stream<Uint8List> get output => _session.stdout;
  @override
  void write(Uint8List data) => _session.stdin.add(data);
  @override
  void resize(int cols, int rows) => _session.resizeTerminal(cols, rows);
  @override
  Future<void> get done => _session.done;
  @override
  int? get exitCode => _session.exitCode;
  @override
  void close() => _session.close();
}
