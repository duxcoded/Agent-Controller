import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/data/recent_tmux.dart';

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
  test('newest first, one per host+name, capped, forget', () async {
    final kv = MemKv();
    final s = RecentTmuxStore(kv, 3);
    await s.touch('h1', 'web');
    await s.touch('h1', 'db');
    await s.touch('h2', 'web');
    await s.touch('h1', 'web'); // again → moves to the top, not duplicated
    expect((await s.all()).map((r) => '${r.hostId}/${r.name}'), ['h1/web', 'h2/web', 'h1/db']);
    await s.touch('h3', 'x');
    expect(await s.all(), hasLength(3));
    await s.forget('h2', 'web');
    expect((await RecentTmuxStore(kv).all()).map((r) => r.name), ['x', 'web']);
  });

  test('damaged data → nothing to resume', () async {
    final kv = MemKv()..m['pygg_ssh_tmux_recent_v1'] = 'nope';
    expect(await RecentTmuxStore(kv).all(), isEmpty);
    kv.m['pygg_ssh_tmux_recent_v1'] = '[{"h":"a","n":"ok","t":1},{"h":"a","n":5,"t":1}]';
    expect((await RecentTmuxStore(kv).all()).map((r) => r.name), ['ok']);
  });

  test('creation time round-trips; unsafe names from storage are dropped', () async {
    final kv = MemKv();
    final s = RecentTmuxStore(kv);
    await s.touch('h', 'web', created: DateTime.fromMillisecondsSinceEpoch(1796032761000));
    expect((await s.all()).single.created!.millisecondsSinceEpoch, 1796032761000);
    kv.m['pygg_ssh_tmux_recent_v1'] = '[{"h":"h","n":"a;rm -rf ~","t":1},{"h":"h","n":"ok","t":1,"c":"x"},{"h":"h","n":"fine","t":1}]';
    expect((await RecentTmuxStore(kv).all()).map((r) => r.name), ['fine']);
  });
}
