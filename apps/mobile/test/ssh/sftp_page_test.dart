import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/data/partial_ledger.dart';
import 'package:pygg_sync/features/ssh/engine/sftp.dart';
import 'package:pygg_sync/features/ssh/sftp/sftp_page.dart';
import 'package:pygg_sync/features/ssh/sftp/transfers.dart';

class FakeFs implements RemoteFs {
  final tree = <String, List<RemoteEntry>>{
    '/home/me': [
      const RemoteEntry(name: 'logs', isDir: true, isLink: false),
      const RemoteEntry(name: '.bashrc', isDir: false, isLink: false, size: 120),
      const RemoteEntry(name: 'notes.txt', isDir: false, isLink: false, size: 2048),
    ],
    '/home/me/logs': [const RemoteEntry(name: 'app.log', isDir: false, isLink: false, size: 5)],
  };
  final calls = <String>[];
  @override
  Future<String> home() async => '/home/me';
  @override
  Future<List<RemoteEntry>> list(String dir) async {
    calls.add('list $dir');
    return tree[dir] ?? (throw SftpFailure('Not found: $dir', missing: true));
  }

  @override
  Future<void> removeFile(String path) async {
    calls.add('rm $path');
    tree['/home/me']!.removeWhere((e) => '/home/me/${e.name}' == path);
  }

  @override
  Future<void> upload(File local, String remoteDir, String name, {required bool overwrite, void Function(int done)? onProgress, CancelToken? cancel, Future<void> Function(String tmpPath)? onTemp, void Function(String tmpPath)? onTempGone}) async {
    calls.add('up $remoteDir/$name overwrite=$overwrite');
    final tmp = '$remoteDir/.$name.pygg-part-${(calls.length * 7919).toRadixString(36).padLeft(6, 'a')}';
    await onTemp?.call(tmp);
    if (failUpload) {
      // The link died: the half-written temp file stays on the host.
      tree[remoteDir]!.add(RemoteEntry(name: tmp.substring(remoteDir.length + 1), isDir: false, isLink: false, size: 3));
      throw Exception('connection lost');
    }
    onTempGone?.call(tmp);
  }

  bool failUpload = false;

  @override
  Future<void> download(String remotePath, File local, {void Function(int done)? onProgress, CancelToken? cancel}) async {
    calls.add('down $remotePath');
    await local.writeAsString('x');
  }

  @override
  Future<RemoteEntry?> stat(String path) async => null;
  @override
  Future<void> mkdir(String path) async => calls.add('mkdir $path');
  @override
  Future<void> rename(String from, String to) async => calls.add('mv $from $to');
  @override
  Future<void> removeDir(String path) async => calls.add('rmdir $path');
  @override
  Future<void> close() async {}
}

class MemKv implements SecureKv {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

class FakeLocal implements LocalFiles {
  FakeLocal(this.dir);
  final Directory dir;
  final saved = <String>[];
  final discarded = <String>[];
  ({File file, String name, int size})? next;
  @override
  Future<({File file, String name, int size})?> pick() async => next;
  @override
  Future<bool> save(File file, String name) async {
    saved.add(name);
    return true;
  }

  @override
  Future<Directory> downloadDir() async => dir;
  @override
  Future<void> discard(File upload) async => discarded.add(upload.path);
}

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('pygg-sftp-ui'));
  tearDown(() => tmp.deleteSync(recursive: true));

  testWidgets('browse, hidden files, delete asks, upload asks before replacing', (tester) async {
    final fs = FakeFs();
    final local = FakeLocal(tmp);
    await tester.pumpWidget(MaterialApp(home: SftpPage(title: 'vps', openFs: () async => fs, local: local)));
    await tester.pumpAndSettle();
    expect(find.text('notes.txt'), findsOneWidget);
    expect(find.text('.bashrc'), findsNothing, reason: 'hidden by default');

    // Folders open; files only show actions (nothing remote is opened).
    await tester.tap(find.text('logs'));
    await tester.pumpAndSettle();
    expect(find.text('app.log'), findsOneWidget);
    await tester.tap(find.text('..'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('notes.txt'));
    await tester.pumpAndSettle();
    expect(find.text('Download to this phone'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(fs.calls.where((c) => c.startsWith('rm')), isEmpty);

    // Upload over an existing name: asked first; "Cancel" uploads nothing.
    final f = File('${tmp.path}/pick')..writeAsStringSync('hello');
    local.next = (file: f, name: 'notes.txt', size: 5);
    await tester.tap(find.byTooltip('Upload'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Replace "notes.txt"'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(fs.calls.where((c) => c.startsWith('up')), isEmpty);
    expect(local.discarded, [f.path], reason: 'the cache copy is removed');

    local.next = (file: f, name: 'new.txt', size: 5);
    await tester.tap(find.byTooltip('Upload'));
    await tester.pumpAndSettle();
    expect(fs.calls, contains('up /home/me/new.txt overwrite=false'));
  });

  testWidgets('download goes to the save dialog and the cache copy is removed', (tester) async {
    final fs = FakeFs();
    final local = FakeLocal(tmp);
    await tester.pumpWidget(MaterialApp(home: SftpPage(title: 'vps', openFs: () async => fs, local: local)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('notes.txt'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('Download to this phone'));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await tester.pumpAndSettle();
    expect(fs.calls, contains('down /home/me/notes.txt'));
    expect(local.saved, ['notes.txt']);
    expect(tmp.listSync(), isEmpty, reason: 'staged download deleted after saving');
  });

  testWidgets('a failed upload is recorded as ours and offered for cleanup; a finished one is not', (tester) async {
    // The ledger's storage futures run on the real event loop: let it turn.
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    final fs = FakeFs()..failUpload = true;
    final local = FakeLocal(tmp);
    final ledger = PartialLedger(MemKv());
    // A user file that only looks like ours is never offered.
    fs.tree['/home/me']!.add(const RemoteEntry(name: '.backup.pygg-part-abc123', isDir: false, isLink: false, size: 9));
    await tester.pumpWidget(MaterialApp(home: SftpPage(title: 'vps', openFs: () async => fs, local: local, ledger: ledger, owner: 'host:1')));
    await tester.pumpAndSettle();
    expect(find.textContaining('unfinished'), findsNothing);

    final f = File('${tmp.path}/pick')..writeAsStringSync('hello');
    local.next = (file: f, name: 'big.bin', size: 5);
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Upload'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle();
    final owned = await tester.runAsync(() => ledger.owned('host:1'));
    expect(owned, hasLength(1));
    expect(find.textContaining('1 unfinished upload'), findsOneWidget);

    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle();
    expect(fs.calls.where((c) => c.startsWith('rm')), [startsWith('rm /home/me/.big.bin.pygg-part-')]);
    expect(await tester.runAsync(() => ledger.owned('host:1')), isEmpty);
    expect(find.textContaining('unfinished'), findsNothing);

    fs.failUpload = false;
    local.next = (file: f, name: 'ok.bin', size: 5);
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Upload'));
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle();
    expect(await tester.runAsync(() => ledger.owned('host:1')), isEmpty, reason: 'finished uploads are forgotten');
  });
}
