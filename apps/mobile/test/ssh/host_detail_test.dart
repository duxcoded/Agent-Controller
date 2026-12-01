import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:pygg_sync/core/e2ee/e2ee.dart' as e2ee;
import 'package:pygg_sync/core/e2ee/pinned_pcs.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/ssh/data/known_hosts_store.dart';
import 'package:pygg_sync/features/ssh/domain/host.dart';
import 'package:pygg_sync/features/ssh/domain/host_link.dart';
import 'package:pygg_sync/features/ssh/domain/known_host.dart';
import 'package:pygg_sync/features/ssh/hosts/host_detail_page.dart';
import 'package:pygg_sync/features/ssh/hosts/host_edit_page.dart';
import 'package:pygg_sync/features/ssh/data/host_store.dart';
import 'package:pygg_sync/features/ssh/terminal/connect.dart';

class MemKv implements SecureKv {
  final m = <String, String>{};
  @override
  Future<String?> read(String key) async => m[key];
  @override
  Future<void> write(String key, String value) async => m[key] = value;
  @override
  Future<void> delete(String key) async => m.remove(key);
}

const dev = '0b0a6f3e-6a4f-4d55-9a46-0d4c2b1e9f10';
const fp = 'SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s';
const relay = 'https://relay.example.com';
final key = Uint8List.fromList(List.filled(32, 0xaa));

ObservedSession running(String k, String status) => ObservedSession(key: k, status: status, lastKnownStatus: status, freshness: 'observed', lastObservedAt: DateTime(2026), source: 'hook', pendingCount: 0);

Future<void> pump(WidgetTester tester, {required HostLink? link, String? configUrl = relay, List<Device>? devices}) async {
  final host = SshHost(id: 'a' * 32, label: 'VPS', address: 'vps.example.com', port: 22, username: 'root', auth: HostAuth.password, createdAt: DateTime(2026), link: link);
  final kv = MemKv();
  await KnownHostsStore(kv).trust(KnownHost(endpoint: host.endpoint.canonical, keyType: 'ssh-ed25519', fingerprint: fp, trustedAt: DateTime(2026)));
  await tester.pumpWidget(ProviderScope(
    overrides: [
      sshHostsProvider.overrideWith((_) async => [host]),
      knownHostsStoreProvider.overrideWithValue(KnownHostsStore(kv)),
      configProvider.overrideWith((_) => configUrl == null ? null : RelayConfig(configUrl, 't')),
      devicesProvider.overrideWith((_) async => devices ??
          [
            Device(id: dev, name: 'vps-01', online: true, platform: 'linux', providers: const {}, sessions: [running('s1', 'running'), running('s2', 'waiting_approval')]),
          ]),
      pinnedPcsProvider.overrideWith((_) async => {dev: PinnedPc(deviceId: dev, keys: e2ee.PublicKeys(key, key), pinnedAt: DateTime(2026))}),
    ],
    child: MaterialApp(home: HostDetailPage(hostId: 'a' * 32)),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('not linked: offers to link', (tester) async {
    await pump(tester, link: null);
    expect(find.text('Link to a paired PC'), findsOneWidget);
    expect(find.text('Open terminal'), findsOneWidget);
  });

  testWidgets('verified: AI status and actions', (tester) async {
    await pump(tester, link: HostLink(deviceId: dev, relay: relay, verified: true, ed25519: e2ee.hexString(key), hostKey: fp, linkedAt: DateTime(2026)));
    expect(find.textContaining('Verified'), findsOneWidget);
    expect(find.text('vps-01'), findsOneWidget);
    expect(find.textContaining('1 running'), findsOneWidget);
    expect(find.textContaining('1 waiting on you'), findsOneWidget);
    expect(find.text('Open PC'), findsOneWidget);
    expect(find.text('Verify'), findsNothing);
  });

  testWidgets('manual: says so and offers Verify', (tester) async {
    await pump(tester, link: HostLink(deviceId: dev, relay: relay, verified: false, linkedAt: DateTime(2026)));
    expect(find.textContaining('Not verified'), findsOneWidget);
    expect(find.text('Verify'), findsOneWidget);
  });

  testWidgets('editing a host keeps its PC link (regression)', (tester) async {
    final kv = MemKv();
    final store = HostStore(kv);
    final link = HostLink(deviceId: dev, relay: relay, verified: true, ed25519: e2ee.hexString(key), hostKey: fp, linkedAt: DateTime(2026));
    await store.save(SshHost(id: 'b' * 32, label: 'VPS', address: 'vps.example.com', port: 22, username: 'root', auth: HostAuth.password, createdAt: DateTime(2026), link: link));
    final router = GoRouter(routes: [
      GoRoute(path: '/', builder: (_, __) => const Text('home')),
      GoRoute(path: '/edit', builder: (_, __) => HostEditPage(hostId: 'b' * 32)),
    ]);
    addTearDown(router.dispose);
    await tester.pumpWidget(ProviderScope(
      overrides: [hostStoreProvider.overrideWithValue(store), credentialVaultProvider.overrideWithValue(CredentialVault(kv))],
      child: MaterialApp.router(routerConfig: router),
    ));
    router.push('/edit');
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextFormField, 'VPS'), 'Production');
    await tester.ensureVisible(find.text('Save'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final saved = (await store.all()).single;
    expect(saved.label, 'Production');
    expect(saved.link?.verified, isTrue, reason: 'the link must survive an edit');
    expect(saved.link?.deviceId, dev);
  });

  testWidgets('PC gone from the relay: no AI data shown', (tester) async {
    await pump(tester, link: HostLink(deviceId: dev, relay: relay, verified: true, ed25519: e2ee.hexString(key), hostKey: fp, linkedAt: DateTime(2026)), devices: const []);
    expect(find.textContaining('not on this phone'), findsOneWidget);
    expect(find.text('Open PC'), findsNothing);
    expect(find.textContaining('running'), findsNothing);
  });

  testWidgets('other relay: unavailable', (tester) async {
    await pump(tester, link: HostLink(deviceId: dev, relay: relay, verified: false, linkedAt: DateTime(2026)), configUrl: 'https://other.example');
    expect(find.textContaining('not on this phone'), findsOneWidget);
    expect(find.text('vps-01'), findsNothing);
  });
}
