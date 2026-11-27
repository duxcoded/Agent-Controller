import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/sessions/new_session.dart';

const deviceId = '0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
final config = RelayConfig('https://sync.example.com', 'a' * 64);
final pc = Device(id: deviceId, name: 'my-pc', online: true, platform: 'win32', providers: const {}, remoteControl: true,
    workspaces: const [Workspace(id: 'pyggsync', name: 'PyggSync')]);

class FakeRemote extends RemoteApi {
  final agents = <String>[];
  @override
  Future<String> start(RelayConfig config, {required String deviceId, required String workspaceId, required String prompt, String agent = 'claude-code', String? commandId, http.Client? client}) async {
    agents.add(agent);
    return newCommandId();
  }
}

void main() {
  test('start sends agent only for Codex; Claude Code stays the default', () async {
    final sent = <Map<String, dynamic>>[];
    final client = MockClient((r) async {
      sent.add(jsonDecode(r.body) as Map<String, dynamic>);
      return http.Response(jsonEncode({'commandId': 'x'}), 202);
    });
    await const RemoteApi().start(config, deviceId: deviceId, workspaceId: 'pyggsync', prompt: 'hi', client: client);
    await const RemoteApi().start(config, deviceId: deviceId, workspaceId: 'pyggsync', prompt: 'hi', agent: 'codex', client: client);
    expect(sent[0].containsKey('agent'), isFalse);
    expect(sent[1]['agent'], 'codex');
  });

  test('not_allowed explains that the PC cannot run that agent', () {
    expect(ApprovalApi.commandError(409, {'error': 'not_allowed'}), contains('cannot run that agent'));
  });

  test('managed runs carry their agent; Claude Code when absent', () {
    Map<String, Object?> m([Object? agent]) => {'managedId': '9c8b7a6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d', 'workspaceId': 'pyggsync', 'status': 'idle', 'lastMessage': '',
          'startedAt': 1, 'updatedAt': 2, if (agent != null) 'agent': agent};
    expect(ManagedSession.tryParse(m())!.agent, 'claude-code');
    expect(ManagedSession.tryParse(m('codex'))!.agent, 'codex');
    expect(ManagedSession.tryParse(m('something-else'))!.agent, 'claude-code');
  });

  testWidgets('New session: Claude Code is preselected; picking Codex starts Codex', (tester) async {
    tester.view.physicalSize = const Size(1080, 4000);
    tester.view.devicePixelRatio = 2.75;
    addTearDown(tester.view.reset);
    final api = FakeRemote();
    await tester.pumpWidget(ProviderScope(overrides: [
      configProvider.overrideWith((ref) => config),
      devicesProvider.overrideWith((ref) async => [pc]),
      remoteApiProvider.overrideWithValue(api),
    ], child: MaterialApp(home: Scaffold(body: NewSessionSheet(paired: true, devices: [pc], ready: [pc])))));
    await tester.pump();
    expect(find.text('What should Claude do?'), findsOneWidget);
    await tester.tap(find.text('Codex'));
    await tester.pump();
    expect(find.text('What should Codex do?'), findsOneWidget);
    await tester.tap(find.text('PyggSync'));
    await tester.enterText(find.byType(TextField), 'Run the tests');
    await tester.pump();
    await tester.tap(find.text('Run on my-pc'));
    await tester.pumpAndSettle();
    expect(api.agents, ['codex']);
  });
}
