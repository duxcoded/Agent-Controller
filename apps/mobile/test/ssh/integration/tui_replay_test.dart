// Replays, through the real fixture, the phone sessions where old text stayed
// on screen (S0): clear + long Vietnamese input, and htop then vim O. The
// xterm buffer must match what the programs drew.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/endpoint.dart';
import 'package:pygg_sync/features/ssh/engine/dartssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/host_key_verifier.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_transport.dart';
import 'package:xterm/xterm.dart';
import 'fixture_lock.dart';

class MemKv implements SecureKv {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

void main() {
  serializeOnFixture();
  final f = File('tool/ssh-fixture/.state/env');
  final env = f.existsSync() ? {for (final l in f.readAsLinesSync()) if (l.contains('=')) l.substring(0, l.indexOf('=')): l.substring(l.indexOf('=') + 1)} : null;

  test('htop, then vim: O on line 1 keeps the old first line visible below', () async {
    final ep = HostEndpoint.parse('127.0.0.1', int.parse(env!['PYGG_SSH_PORT']!));
    final tr = DartsshTransport();
    await tr.connect(ep, PasswordAuth('pygg', env['PYGG_SSH_PASSWORD']!), HostKeyVerifier(endpoint: ep, store: KnownHostsStore(MemKv()), prompt: (_, __, ___) async => true));
    final term = Terminal(maxLines: 5000)..resize(51, 22);
    final pty = await tr.openPty(cols: 51, rows: 22);
    final dec = const Utf8Decoder(allowMalformed: true).startChunkedConversion(_Sink(term.write));
    pty.output.listen((b) {
      dec.add(b);
    });
    Future<void> send(String s) async {
      pty.write(utf8.encode(s));
      await Future<void>.delayed(const Duration(milliseconds: 600));
    }

    await Future<void>.delayed(const Duration(milliseconds: 800));
    await send("printf 'first line\\nsecond line\\nthird\\n' > v.txt\r");
    await send('htop\r');
    await Future<void>.delayed(const Duration(seconds: 2));
    await send('q');
    await send('vim v.txt\r');
    await send('ggOxin chao tu vim');
    await send('\x1b');
    final screen = [for (var i = 0; i < term.viewHeight; i++) term.buffer.lines[term.buffer.lines.length - term.viewHeight + i].toString().trimRight()];
    await send(':q!\r');
    pty.close();
    tr.close();
    expect(screen.take(4).toList(), ['xin chao tu vim', 'first line', 'second line', 'third']);
  }, skip: env == null ? 'fixture down' : null);

  for (final lang in [null, 'C.UTF-8']) {
    test('clear + long Vietnamese input, LANG=$lang', () async {
      final ep = HostEndpoint.parse('127.0.0.1', int.parse(env!['PYGG_SSH_PORT']!));
      final tr = DartsshTransport();
      await tr.connect(ep, PasswordAuth('pygg', env['PYGG_SSH_PASSWORD']!), HostKeyVerifier(endpoint: ep, store: KnownHostsStore(MemKv()), prompt: (_, __, ___) async => true));
      final term = Terminal(maxLines: 5000)..resize(51, 22);
      final pty = await tr.openPty(cols: 51, rows: 22);
      final dec = const Utf8Decoder(allowMalformed: true).startChunkedConversion(_Sink(term.write));
      pty.output.listen((b) {
        dec.add(b);
      });
      Future<void> send(String s) async {
        pty.write(utf8.encode(s));
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }

      await Future<void>.delayed(const Duration(milliseconds: 800));
      if (lang != null) await send('export LANG=$lang\r');
      await send('clear\r');
      await send('echo tieeng vieetj co dau\r');
      await send('Nhấn vào một đoạn để dán vào hộp văn bản.\r');
      await send('echo Nhấn vào một đoạn để dán vào hộp văn bản.\r');
      final screen = [for (var i = 0; i < term.buffer.lines.length; i++) term.buffer.lines[i].toString().trimRight()];
      pty.close();
      tr.close();
      expect(screen.any((l) => l.contains('general') || l.contains('pine')), isFalse);
    }, skip: env == null ? 'fixture down' : null);
  }
}

class _Sink implements Sink<String> {
  _Sink(this.f);
  final void Function(String) f;
  @override
  void add(String data) => f(data);
  @override
  void close() {}
}
