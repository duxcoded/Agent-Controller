import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/data/partial_ledger.dart';
import 'package:pygg_sync/features/ssh/engine/sftp.dart';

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
  RemoteEntry f(String n, {bool dir = false, bool link = false}) => RemoteEntry(name: n, isDir: dir, isLink: link);

  test('only files this phone recorded are offered — never by name alone', () {
    final entries = [
      f('.big.bin.pygg-part-ab12cd'), // ours, unfinished
      f('.backup.pygg-part-abc123'), // a user file that happens to match the naming
      f('.other.pygg-part-zz99aa'), // another device's upload in progress
      f('.dir.pygg-part-ab12cd', dir: true),
      f('big.bin'),
      f('.run.pygg-part-qq11ww'), // ours, still uploading on this screen
    ];
    final got = DartsshFs.leftoverPartials(
      entries,
      '/home/u',
      owned: {'/home/u/.big.bin.pygg-part-ab12cd', '/home/u/.dir.pygg-part-ab12cd', '/home/u/.run.pygg-part-qq11ww', '/elsewhere/.big.bin.pygg-part-ab12cd'},
      running: {'/home/u/.run.pygg-part-qq11ww'},
    );
    expect(got.map((e) => e.name), ['.big.bin.pygg-part-ab12cd']);
  });

  group('PartialLedger', () {
    test('add/remove per host, survives a round trip, capped', () async {
      final kv = MemKv();
      final l = PartialLedger(kv, 3);
      await l.add('host:a', '/x/1');
      await l.add('host:b', '/y/1');
      for (var i = 2; i <= 5; i++) {
        await l.add('host:a', '/x/$i');
      }
      expect(await PartialLedger(kv).owned('host:a'), {'/x/3', '/x/4', '/x/5'});
      expect(await l.owned('host:b'), {'/y/1'});
      await l.remove('host:b', '/y/1');
      expect(await l.owned('host:b'), isEmpty);
    });

    test('damaged data means "nothing owned" (never a deletion)', () async {
      final kv = MemKv()..m['pygg_ssh_partials_v1'] = '{not json';
      expect(await PartialLedger(kv).owned('host:a'), isEmpty);
      kv.m['pygg_ssh_partials_v1'] = '{"host:a": [1, "/ok", {"x":1}]}';
      expect(await PartialLedger(kv).owned('host:a'), {'/ok'});
    });

    test('concurrent adds are not lost', () async {
      final l = PartialLedger(MemKv());
      await Future.wait([for (var i = 0; i < 10; i++) l.add('h', '/p/$i')]);
      expect(await l.owned('h'), hasLength(10));
    });
    test('the whole record is bounded (old hosts dropped first)', () async {
      final l = PartialLedger(MemKv(), 50, 5);
      for (var i = 0; i < 4; i++) {
        await l.add('old', '/o/$i');
      }
      for (var i = 0; i < 3; i++) {
        await l.add('new', '/n/$i');
      }
      expect(await l.owned('new'), hasLength(3));
      expect(await l.owned('old'), isEmpty, reason: 'over the total cap: the other host goes');
    });
  });
}
