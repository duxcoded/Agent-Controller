import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/sessions/observed_session_card.dart';
import 'package:pygg_sync/features/sessions/session_chat.dart';

final config=RelayConfig('https://sync.example.com',List.filled(64,'a').join());
const deviceId='0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
final key=List.filled(64,'c').join();
final now=DateTime.now().millisecondsSinceEpoch;

Map<String,Object?> sessionJson({bool canContinue=true,String status='idle',String? reply='Done. I added **tests** and ran `npm test`.'})=>{'sessionKey':key,'status':status,'lastKnownStatus':status,
  'freshness':'observed','lastObservedAt':now,'source':'official_hook','pendingCount':0,'provider':'claude-code','project':'pygg-test','lastReply':reply,'canContinue':canContinue};

Device pc({bool canContinue=true,String status='idle',List<Object?> managed=const []})=>Device.fromJson({'deviceId':deviceId,'name':'my-pc','online':true,'platform':'win32','providers':const [],
  'sessions':[sessionJson(canContinue:canContinue,status:status)],'managed':managed});

class FakeChat extends RemoteApi {
  FakeChat(this.transcripts);
  final List<Transcript> transcripts;
  int asked=0;
  final sent=<String>[];
  @override
  Future<String> transcript(RelayConfig config,{required String deviceId,required String sessionKey,String? commandId,http.Client? client})async{asked++;return '22222222-2222-4222-8222-22222222222$asked';}
  @override
  Future<Transcript?> fetchTranscript(RelayConfig config,String commandId,{String? deviceId,http.Client? client})async=>transcripts[(asked-1).clamp(0,transcripts.length-1)];
  @override
  Future<String> continueSession(RelayConfig config,{required String deviceId,required String sessionKey,required String prompt,String? commandId,http.Client? client})async{sent.add(prompt);return newCommandId();}
}

Transcript chat(List<(String,String)> m)=>Transcript(messages:[for(final (r,t) in m) TranscriptMessage(role:r,text:t,at:DateTime.now())],truncated:false);

class _Devices extends StateNotifier<List<Device>>{_Devices(super.s);}
final _devicesState=StateNotifierProvider<_Devices,List<Device>>((ref)=>_Devices(const []));

Future<ProviderContainer> pump(WidgetTester tester,List<Device> devices,RemoteApi api)async{
  tester.view.physicalSize=const Size(1080,2280);
  tester.view.devicePixelRatio=2.75;
  addTearDown(tester.view.reset);
  final container=ProviderContainer(overrides:[
    configProvider.overrideWith((ref)=>config),
    _devicesState.overrideWith((ref)=>_Devices(devices)),
    devicesProvider.overrideWith((ref)async=>ref.watch(_devicesState)),
    remoteApiProvider.overrideWithValue(api),
  ]);
  addTearDown(container.dispose);
  await tester.pumpWidget(UncontrolledProviderScope(container:container,child:MaterialApp(home:Scaffold(body:SessionChat(deviceId:deviceId,sessionKey:key,pollEvery:const Duration(milliseconds:100))))));
  await tester.pump();
  await tester.pump(const Duration(milliseconds:300));
  return container;
}

void main(){
  test('transcript and continue send the contract bodies; polling answers',()async{
    final bodies=<Map<String,dynamic>>[];
    final post=MockClient((req)async{final b=jsonDecode(req.body) as Map<String,dynamic>;bodies.add(b);return http.Response(jsonEncode({'commandId':b['commandId']}),202);});
    final id=await const RemoteApi().transcript(config,deviceId:deviceId,sessionKey:key,client:post);
    await const RemoteApi().continueSession(config,deviceId:deviceId,sessionKey:key,prompt:'Next step',client:post);
    expect({...bodies[0]}..remove('commandId'),{'deviceId':deviceId,'type':'transcript','sessionKey':key});
    expect({...bodies[1]}..remove('commandId'),{'deviceId':deviceId,'type':'continue','sessionKey':key,'prompt':'Next step'});
    var status=404;var payload='{"error":"not_ready"}';
    final get=MockClient((req)async{expect(req.url.path,'/v1/transcripts/$id');return http.Response(payload,status);});
    expect(await const RemoteApi().fetchTranscript(config,id,client:get),isNull);
    status=200;payload=jsonEncode({'messages':[{'role':'user','text':'hi','at':now},{'role':'tool','text':'Used Bash','at':null},{'role':'bogus','text':'x'}],'truncated':true});
    final t=(await const RemoteApi().fetchTranscript(config,id,client:get))!;
    expect(t.messages.map((m)=>m.role),['user','tool']);
    expect(t.truncated,isTrue);
    final off=MockClient((_)async=>http.Response('{"error":"conversations_off"}',403));
    await expectLater(const RemoteApi().transcript(config,deviceId:deviceId,sessionKey:key,client:off),throwsA(isA<ApprovalFailure>().having((e)=>e.message,'m',contains('sharing is off'))));
  });

  test('lastReply and canContinue are read; long replies dropped',(){
    final s=ObservedSession.fromJson(sessionJson());
    expect(s.canContinue,isTrue);
    expect(s.lastReply,startsWith('Done.'));
    expect(ObservedSession.fromJson({...sessionJson(),'lastReply':'x'*301}).lastReply,isNull);
    expect(ObservedSession.fromJson({...sessionJson()}..remove('canContinue')).canContinue,isFalse);
  });

  testWidgets('session card shows the last reply',(tester)async{
    final d=pc();
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:ListView(children:[ObservedSessionCard(device:d,session:d.sessions.single)]))));
    expect(find.textContaining('I added tests'),findsOneWidget);
    expect(find.textContaining('**'),findsNothing,reason:'the one-line preview drops Markdown');
  });

  testWidgets('chat shows bubbles, tool lines and simple markdown',(tester)async{
    final api=FakeChat([chat([('user','Add tests'),('tool','Used Bash · Edit'),('assistant','## Summary\n- added **two** tests\n```js\nconst x=(a)=>a;\n```')])]);
    await pump(tester,[pc()],api);
    expect(find.text('Add tests'),findsOneWidget);
    expect(find.text('Used Bash · Edit'),findsOneWidget);
    expect(find.text('Summary'),findsOneWidget);
    expect(find.textContaining('two'),findsWidgets);
    expect(find.text('const x=(a)=>a;'),findsOneWidget);
    expect(find.byTooltip('Send'),findsOneWidget);
  });

  testWidgets('without permission to continue the composer explains why',(tester)async{
    await pump(tester,[pc(canContinue:false)],FakeChat([chat([('assistant','Hi')])]));
    expect(find.byTooltip('Send'),findsNothing);
    expect(find.textContaining('Turn on Remote control and allow this folder in Pygg Sync on my-pc'),findsOneWidget);
  });

  testWidgets('sending continues the session, shows it running, then reloads when idle',(tester)async{
    final api=FakeChat([chat([('assistant','First answer')]),chat([('assistant','First answer'),('user','Do more'),('assistant','Second answer')])]);
    final container=await pump(tester,[pc()],api);
    await tester.enterText(find.byType(TextField),'Do more');
    await tester.pump();
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds:300));
    expect(api.sent,['Do more']);
    expect(find.text('Running on my-pc…'),findsOneWidget);
    expect(find.text('Do more'),findsOneWidget);
    // The PC reports the managed turn, then idle.
    Map<String,Object?> m(String status)=>{'managedId':'9c8b7a6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d','workspaceId':'pygg-test','sessionKey':key,'status':status,'activity':null,
      'lastMessage':'','startedAt':DateTime.now().millisecondsSinceEpoch,'updatedAt':DateTime.now().add(const Duration(seconds:2)).millisecondsSinceEpoch};
    container.read(_devicesState.notifier).state=[pc(managed:[m('running')])];
    await tester.pump();await tester.pump(const Duration(milliseconds:300));
    expect(find.text('Stop'),findsOneWidget);
    container.read(_devicesState.notifier).state=[pc(managed:[m('idle')])];
    await tester.pump();await tester.pump(const Duration(milliseconds:300));await tester.pump(const Duration(milliseconds:300));
    expect(api.asked,2);
    expect(find.text('Second answer'),findsOneWidget);
  });

  testWidgets('a PC that never answers means conversations are not shared',(tester)async{
    final api=_Silent();
    tester.view.physicalSize=const Size(1080,2280);tester.view.devicePixelRatio=2.75;addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(overrides:[
      configProvider.overrideWith((ref)=>config),
      devicesProvider.overrideWith((ref)async=>[pc()]),
      remoteApiProvider.overrideWithValue(api),
    ],child:MaterialApp(home:Scaffold(body:SessionChat(deviceId:deviceId,sessionKey:key,pollEvery:const Duration(milliseconds:100),giveUpAfter:const Duration(milliseconds:500))))));
    await tester.pump();
    for(var i=0;i<10;i++){await tester.pump(const Duration(milliseconds:100));}
    expect(find.textContaining('Conversations are not shared from this PC'),findsOneWidget);
  });

  testWidgets('while Claude works the composer says so instead of asking for Remote control',(tester)async{
    Map<String,Object?> m(String status)=>{'managedId':'9c8b7a6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d','workspaceId':'pygg-test','sessionKey':key,'status':status,'activity':null,
      'lastMessage':'','startedAt':now,'updatedAt':now};
    await pump(tester,[pc(canContinue:false,managed:[m('waiting_approval')])],FakeChat([chat([('assistant','Hi')])]));
    expect(find.text('Claude is waiting for your answer above. You can reply when it finishes.'),findsOneWidget);
    expect(find.textContaining('Turn on Remote control'),findsNothing);
  });

  test('consecutive tool lines merge with repeats counted',(){
    final out=compactTools([for(final x in ['Used Bash · Bash','Used Edit','Used Bash']) TranscriptMessage(role:'tool',text:x),const TranscriptMessage(role:'assistant',text:'ok'),const TranscriptMessage(role:'tool',text:'Used Grep')]);
    expect(out.map((m)=>m.text),['Used Bash ×3 · Edit','ok','Used Grep']);
  });

  testWidgets('long messages are cut with Show all',(tester)async{
    final long=[for(var i=0;i<40;i++) 'line $i'].join('\n');
    await pump(tester,[pc()],FakeChat([chat([('assistant',long)])]));
    expect(find.textContaining('line 39',findRichText:true),findsNothing);
    await tester.tap(find.text('Show all'));
    await tester.pump();
    expect(find.textContaining('line 39',findRichText:true),findsOneWidget);
  });

  testWidgets('markdown links show only their text',(tester)async{
    await pump(tester,[pc()],FakeChat([chat([('assistant','Changed [math.js](math.js:4) and [docs](docs/a.md).')])]));
    expect(find.textContaining('math.js:4'),findsNothing);
    expect(find.textContaining('Changed math.js and docs.',findRichText:true),findsOneWidget);
  });
  testWidgets('an interrupted session the PC can resume says so and keeps the reply box',(tester)async{
    final api=FakeChat([chat([('user','Run the migration'),('assistant','Starting the migration.')])]);
    await pump(tester,[pc(status:'interrupted')],api);
    expect(find.text(ObservedSession.resumeHint),findsOneWidget);
    expect(find.byType(TextField),findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled,isNot(false));
    expect(find.textContaining('Pygg Sync on my-pc'),findsNothing,reason:'nothing sends the user to the PC');
    await tester.enterText(find.byType(TextField),'Go on');
    await tester.pump();
    await tester.tap(find.byTooltip('Send'));
    await tester.pump();
    expect(api.sent,['Go on']);
  });

  testWidgets('the session card shows the resume line only while the PC can continue it',(tester)async{
    Future<void> card(bool canContinue)async{
      final d=pc(status:'interrupted',canContinue:canContinue);
      await tester.pumpWidget(MaterialApp(home:Scaffold(body:ObservedSessionCard(device:d,session:d.sessions.single))));
    }
    await card(true);
    expect(find.text(ObservedSession.resumeHint),findsOneWidget);
    expect(find.text('Interrupted'),findsOneWidget);
    await card(false);
    expect(find.text(ObservedSession.resumeHint),findsNothing);
  });

}

class _Silent extends RemoteApi {
  @override
  Future<String> transcript(RelayConfig config,{required String deviceId,required String sessionKey,String? commandId,http.Client? client})async=>'33333333-3333-4333-8333-333333333333';
  @override
  Future<Transcript?> fetchTranscript(RelayConfig config,String commandId,{String? deviceId,http.Client? client})async=>null;

}
