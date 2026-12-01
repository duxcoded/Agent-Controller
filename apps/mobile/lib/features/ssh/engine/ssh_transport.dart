import 'package:flutter/foundation.dart';
import '../domain/endpoint.dart';
import 'host_key_verifier.dart';
import 'link_health.dart';
import 'sftp.dart';

/// How to sign in, handed to the transport for one connection only. Secrets
/// are read from the vault just before connecting and not kept afterwards.
sealed class SshAuth {
  const SshAuth(this.username);
  final String username;
}

class PasswordAuth extends SshAuth {
  const PasswordAuth(super.username, this.password);
  final String password;
}

class PrivateKeyAuth extends SshAuth {
  const PrivateKeyAuth(super.username, this.pem, {this.passphrase});
  /// OpenSSH or PEM private key text.
  final String pem;
  final String? passphrase;
}

/// Why a connection ended or never started. Each has its own message in the
/// UI; none of them carries a secret.
enum SshFailure { network, timeout, hostKeyUnknownDeclined, hostKeyChanged, hostKeyStoreDamaged, badKey, authRejected, closed }

class SshError implements Exception {
  const SshError(this.kind, [this.detail]);
  final SshFailure kind;
  /// Library text for logs/diagnostics; never includes credentials.
  final String? detail;
  @override
  String toString() => 'SshError(${kind.name})';
}

/// A PTY shell on the remote host. Bytes in, bytes out: decoding belongs to
/// the terminal emulator, which keeps UTF-8 sequences split across packets.
abstract interface class PtyChannel {
  Stream<Uint8List> get output;
  void write(Uint8List data);
  void resize(int cols, int rows);
  /// Completes when the remote side closes the channel.
  Future<void> get done;
  /// The remote command's exit status once it has ended by itself (a shell's
  /// `exit`, a tmux detach). Null while running, and when the channel went
  /// away without one (the link dropped, the session was killed).
  int? get exitCode;
  void close();
}

/// A long-running command (e.g. `tail -F`) whose output arrives as it is
/// written. [close] stops it.
abstract interface class ExecStream {
  Stream<Uint8List> get stdout;
  Stream<Uint8List> get stderr;
  /// Completes when the command ends (null if the server did not say).
  Future<int?> get exitCode;
  void close();
}

class ExecResult {
  const ExecResult(this.exitCode, this.stdout, this.stderr);
  final int? exitCode;
  final String stdout;
  final String stderr;
  bool get ok => exitCode == 0;
}

abstract interface class SshTransport {
  /// Connects, verifies the host key with [verifier] (always: there is no way
  /// to skip it), then authenticates. Throws [SshError].
  Future<void> connect(HostEndpoint endpoint, SshAuth auth, HostKeyVerifier verifier);
  /// A shell, or [command] (from a fixed grammar, never user text) in a PTY.
  Future<PtyChannel> openPty({required int cols, required int rows, String term = 'xterm-256color', String? command});

  /// Runs [command] without a PTY and collects its output (capped).
  Future<ExecResult> exec(String command, {Duration timeout = const Duration(seconds: 15)});

  /// Runs [command] (from a fixed grammar) streaming its output. It runs in
  /// a PTY so that [ExecStream.close] really stops it on the host; stderr is
  /// merged into stdout.
  Future<ExecStream> stream(String command);

  /// An SFTP session on this connection (needs the server's sftp subsystem).
  Future<RemoteFs> sftp();

  /// Connection quality from pings that the server must answer.
  ValueListenable<LinkHealth> get health;
  /// Ping now (e.g. back in the foreground).
  void checkNow();
  /// True when the connection was closed because the host stopped answering.
  bool get lostNoReply;
  Future<void> get done;
  void close();
}
