import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

/// `flutter test` runs files in parallel. The fixture is one sshd, and the
/// MITM test restarts it and reads its log, so fixture files take turns:
/// call this at the top of main().
void serializeOnFixture() {
  RandomAccessFile? lock;
  setUpAll(() async {
    final dir = Directory('tool/ssh-fixture/.state');
    if (!dir.existsSync()) return;
    lock = await File('${dir.path}/test.lock').open(mode: FileMode.write);
    await lock!.lock(FileLock.blockingExclusive);
  });
  tearDownAll(() async {
    await lock?.unlock();
    await lock?.close();
  });
}
