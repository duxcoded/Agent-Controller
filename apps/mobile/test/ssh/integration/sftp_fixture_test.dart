// SFTP against the real fixture (OpenSSH internal-sftp). Skipped when down.
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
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
  late DartsshTransport t;
  late RemoteFs fs;
  late Directory tmp;
  late String home, dir;

  setUp(() async {
    if (env == null) return;
    final ep = HostEndpoint.parse('127.0.0.1', int.parse(env['PYGG_SSH_PORT']!));
    t = DartsshTransport();
    await t.connect(ep, PasswordAuth('pygg', env['PYGG_SSH_PASSWORD']!), HostKeyVerifier(endpoint: ep, store: KnownHostsStore(MemKv()), prompt: (_, __, ___) async => true));
    fs = await t.sftp();
    home = await fs.home();
    dir = RemotePath.join(home, 'sftp-test-${Random().nextInt(1 << 30)}');
    await fs.mkdir(dir);
    tmp = Directory.systemTemp.createTempSync('pygg-sftp');
  });

  tearDown(() async {
    if (env == null) return;
    await t.exec("rm -rf '$dir'");
    await fs.close();
    t.close();
    tmp.deleteSync(recursive: true);
  });

  File bigFile(int mb) {
    final file = File('${tmp.path}/big.bin');
    final r = Random(7);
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

  String sha(File f) => sha256.convert(f.readAsBytesSync()).toString();

  test('upload 20 MB, download it back, hashes match; remote sha256sum agrees', () async {
    final src = bigFile(20);
    var last = 0;
    await fs.upload(src, dir, 'big.bin', overwrite: false, onProgress: (n) => last = n);
    expect(last, src.lengthSync());
    final listing = await fs.list(dir);
    expect(listing.map((e) => e.name), ['big.bin'], reason: 'no temporary file left behind');
    expect(listing.single.size, src.lengthSync());
    final remoteSum = (await t.exec("sha256sum '$dir/big.bin'")).stdout.split(' ').first;
    expect(remoteSum, sha(src));

    final back = File('${tmp.path}/back.bin');
    await fs.download(RemotePath.join(dir, 'big.bin'), back);
    expect(sha(back), sha(src));
    expect(File('${back.path}.part').existsSync(), isFalse);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 3)));

  test('cancelled upload leaves nothing on the server', () async {
    final src = bigFile(20);
    final cancel = CancelToken();
    String? temp, gone;
    final up = fs.upload(src, dir, 'big.bin', overwrite: false, cancel: cancel, onTemp: (p) async => temp = p, onTempGone: (p) => gone = p, onProgress: (n) {
      if (n > 2 << 20) cancel.cancel();
    });
    await expectLater(up, throwsA(isA<TransferCancelled>()));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(await fs.list(dir), isEmpty, reason: 'neither big.bin nor a .pygg-part file');
    expect(temp, isNotNull);
    expect(gone, temp, reason: 'the temp file was removed and reported gone, so it is forgotten');
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

  test('cancelled download leaves no local file', () async {
    final src = bigFile(20);
    await fs.upload(src, dir, 'big.bin', overwrite: false);
    final back = File('${tmp.path}/back.bin');
    final cancel = CancelToken();
    await expectLater(
      fs.download(RemotePath.join(dir, 'big.bin'), back, cancel: cancel, onProgress: (n) {
        if (n > 2 << 20) cancel.cancel();
      }),
      throwsA(isA<TransferCancelled>()),
    );
    expect(back.existsSync(), isFalse);
    expect(File('${back.path}.part').existsSync(), isFalse);
  }, skip: skip, timeout: const Timeout(Duration(minutes: 2)));

  test('replace only after the new upload is complete; refuse without overwrite', () async {
    final a = File('${tmp.path}/a.txt')..writeAsStringSync('old');
    final b = File('${tmp.path}/b.txt')..writeAsStringSync('new content');
    await fs.upload(a, dir, 'x.txt', overwrite: false);
    await expectLater(fs.upload(b, dir, 'x.txt', overwrite: false), throwsA(isA<SftpFailure>().having((e) => e.exists, 'exists', isTrue)));
    expect((await t.exec("cat '$dir/x.txt'")).stdout, 'old');
    await fs.upload(b, dir, 'x.txt', overwrite: true);
    expect((await t.exec("cat '$dir/x.txt'")).stdout, 'new content');
    expect((await fs.list(dir)).map((e) => e.name), ['x.txt']);
  }, skip: skip);

  test('a file that appears at the target during the upload is never replaced', () async {
    final b = File('${tmp.path}/b.txt')..writeAsStringSync('mine');
    await expectLater(
      fs.upload(b, dir, 'x.txt', overwrite: false, onTemp: (_) async {
        await t.exec("echo someone-else > '$dir/x.txt'");
      }),
      throwsA(isA<SftpFailure>().having((e) => e.exists, 'exists', isTrue)),
    );
    expect((await t.exec("cat '$dir/x.txt'")).stdout.trim(), 'someone-else');
    expect((await t.exec("ls -A '$dir'")).stdout.trim(), 'x.txt', reason: 'temp removed');
  }, skip: skip);

  test('overwrite without posix-rename: old file moved aside, then removed', () async {
    DartsshFs.plainRenameForTest = true;
    addTearDown(() => DartsshFs.plainRenameForTest = false);
    final a = File('${tmp.path}/a.txt')..writeAsStringSync('old');
    final b = File('${tmp.path}/b.txt')..writeAsStringSync('new content');
    await fs.upload(a, dir, 'x.txt', overwrite: false);
    String? gone;
    await fs.upload(b, dir, 'x.txt', overwrite: true, onTempGone: (p) => gone = p);
    expect((await t.exec("cat '$dir/x.txt'")).stdout, 'new content');
    expect((await t.exec("ls -A '$dir'")).stdout.trim(), 'x.txt', reason: 'no temp or old copy left');
    expect(gone, isNotNull);
  }, skip: skip);

  test('mkdir, rename (no clobber), delete file, delete only empty folders', () async {
    final a = File('${tmp.path}/a.txt')..writeAsStringSync('a');
    await fs.mkdir(RemotePath.join(dir, 'sub'));
    await fs.upload(a, RemotePath.join(dir, 'sub'), 'a.txt', overwrite: false);
    await fs.upload(a, dir, 'b.txt', overwrite: false);
    await expectLater(fs.rename(RemotePath.join(dir, 'b.txt'), RemotePath.join(dir, 'sub')), throwsA(isA<SftpFailure>().having((e) => e.exists, 'exists', isTrue)));
    await fs.rename(RemotePath.join(dir, 'b.txt'), RemotePath.join(dir, 'c.txt'));
    expect((await fs.list(dir)).map((e) => e.name), ['sub', 'c.txt']);
    await expectLater(fs.removeDir(RemotePath.join(dir, 'sub')), throwsA(isA<SftpFailure>()));
    await fs.removeFile(RemotePath.join(RemotePath.join(dir, 'sub'), 'a.txt'));
    await fs.removeDir(RemotePath.join(dir, 'sub'));
    await fs.removeFile(RemotePath.join(dir, 'c.txt'));
    expect(await fs.list(dir), isEmpty);
  }, skip: skip);

  test('permission denied is reported as such', () async {
    await expectLater(fs.list('/root'), throwsA(isA<SftpFailure>().having((e) => e.permission, 'permission', isTrue)));
    final a = File('${tmp.path}/a.txt')..writeAsStringSync('a');
    await expectLater(fs.upload(a, '/etc', 'pygg.txt', overwrite: false), throwsA(isA<SftpFailure>().having((e) => e.permission, 'permission', isTrue)));
  }, skip: skip);

  test('path helpers', () {
    expect(RemotePath.join('/', 'a'), '/a');
    expect(RemotePath.join('/home/x', 'a b'), '/home/x/a b');
    for (final bad in ['', '.', '..', 'a/b', '../x']) {
      expect(() => RemotePath.join('/home', bad), throwsArgumentError, reason: bad);
    }
    expect(RemotePath.parent('/home/x'), '/home');
    expect(RemotePath.parent('/home'), '/');
    expect(RemotePath.crumbs('/home/x').map((c) => c.$2), ['/', '/home', '/home/x']);
  });
}
