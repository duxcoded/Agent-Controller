// SFTP when the connection dies mid-transfer (the host drops every SSH
// session, like a network loss). Needs the Docker fixture.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/endpoint.dart';
import 'package:pygg_sync/features/ssh/engine/dartssh_transport.dart';
import 'package:pygg_sync/features/ssh/engine/host_key_verifier.dart';
import 'package:pygg_sync/features/ssh/engine/sftp.dart';
import 'package:pygg_sync/features/ssh/engine/ssh_transport.dart';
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
  final skip = env == null ? 'fixture down' : null;
  late Directory tmp;
  late String dir;

  Future<DartsshTransport> connect() async {
    final ep = HostEndpoint.parse('127.0.0.1', int.parse(env!['PYGG_SSH_PORT']!));
    final t = DartsshTransport();
    await t.connect(ep, PasswordAuth('pygg', env['PYGG_SSH_PASSWORD']!), HostKeyVerifier(endpoint: ep, store: KnownHostsStore(MemKv()), prompt: (_, __, ___) async => true));
    return t;
  }

  // The host ends every SSH session (sshd's listener keeps running).
  Future<void> dropAll() async {
    final r = await Process.run('docker', ['exec', 'pygg-ssh-fixture', 'pkill', '-f', 'sshd-session']);
    expect(r.exitCode, anyOf(0, 1), reason: '${r.stderr}');
  }

  File bigFile(int mb) {
    final file = File('${tmp.path}/big.bin');
    final r = Random(9);
    final sink = file.openSync(mode: FileMode.write);
    final chunk = Uint8List(1 << 20);
    for (var i = 0; i < mb; i++) {
      for (var j = 0; j < chunk.length; j++) {
        chunk[j] = r.nextInt(256);
      }
      sink.writeFromSync(chunk);
    }
    sink.closeSync();
    return file;
  }

  setUp(() async {
    if (env == null) return;
    tmp = Directory.systemTemp.createTempSync('pygg-sftp-drop');
    dir = 'sftp-drop-${Random().nextInt(1 << 30)}';
    final t = await connect();
    await t.exec("mkdir -p ~/'$dir'");
    t.close();
  });

  tearDown(() async {
    if (env == null) return;
    final t = await connect();
    await t.exec("rm -rf ~/'$dir'");
    t.close();
    tmp.deleteSync(recursive: true);
  });

  test('upload: link dies → fails promptly; the target name never appears', () async {
    final src = bigFile(30);
    final t = await connect();
    final fs = await t.sftp();
    final remoteDir = RemotePath.join(await fs.home(), dir);
    var dropped = false;
    String? temp, gone;
    final up = fs.upload(src, remoteDir, 'big.bin', overwrite: false, onTemp: (p) async => temp = p, onTempGone: (p) => gone = p, onProgress: (n) {
      if (!dropped && n > 3 << 20) {
        dropped = true;
        dropAll();
      }
    });
    await expectLater(up.timeout(const Duration(seconds: 30)), throwsA(isNot(isA<TimeoutException>())));
    t.close();
    expect(gone, isNull, reason: 'removing it failed (link down), so it must stay recorded');
    final check = await connect();
    final ls = (await check.exec("ls -A ~/'$dir'")).stdout.trim();
    check.close();
    expect(ls.split('\n'), isNot(contains('big.bin')), reason: 'a half file must never take the real name: $ls');
    // What is left is exactly the temp file this upload reported (and so
    // recorded as ours): that one, and only that one, is offered for cleanup.
    final entries = [for (final n in ls.split('\n').where((n) => n.isNotEmpty)) RemoteEntry(name: n, isDir: false, isLink: false)];
    expect(DartsshFs.leftoverPartials(entries, remoteDir, owned: {temp!}).map((e) => RemotePath.join(remoteDir, e.name)), [temp], reason: ls);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

  test('download: link dies → fails promptly; no file under the real name', () async {
    final src = bigFile(30);
    var t = await connect();
    var fs = await t.sftp();
    final remoteDir = RemotePath.join(await fs.home(), dir);
    await fs.upload(src, remoteDir, 'big.bin', overwrite: false);
    t.close();
    t = await connect();
    fs = await t.sftp();
    final back = File('${tmp.path}/back.bin');
    var dropped = false;
    final down = fs.download(RemotePath.join(remoteDir, 'big.bin'), back, onProgress: (n) {
      if (!dropped && n > 3 << 20) {
        dropped = true;
        dropAll();
      }
    });
    await expectLater(down.timeout(const Duration(seconds: 30)), throwsA(isNot(isA<TimeoutException>())));
    t.close();
    expect(back.existsSync(), isFalse, reason: 'only a complete download gets the real name');
    expect(File('${back.path}.part').existsSync(), isFalse, reason: 'the partial file is cleaned up');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));
}
