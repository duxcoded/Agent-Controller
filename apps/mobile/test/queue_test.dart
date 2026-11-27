import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/approvals/approval_widgets.dart';
import 'package:pygg_sync/features/remote/queue_widgets.dart';

final config=RelayConfig('https://sync.example.com',List.filled(64,'a').join());
const deviceId='0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
String tid(int n)=>'00000000-0000-4000-8000-${n.toString().padLeft(12,'0')}';

Map<String,Object?> task(int n,String state,{String preview=''})=>{'taskId':tid(n),'position':n,'state':state,'preview':preview.isEmpty?'Task $n':preview,
  'createdAt':DateTime.now().millisecondsSinceEpoch,'updatedAt':DateTime.now().millisecondsSinceEpoch};

class FakeRemote extends RemoteApi {
  final calls=<String>[];
  @override
  Future<String> enqueue(RelayConfig config,{required String deviceId,required String workspaceId,required String prompt,String? commandId,http.Client? client})async{calls.add('enqueue $workspaceId $prompt');return newCommandId();}
  @override
  Future<String> cancel(RelayConfig config,{required String deviceId,required String taskId,String? commandId,http.Client? client})async{calls.add('cancel $taskId');return newCommandId();}
  @override
  Future<String> move(RelayConfig config,{required String deviceId,required String taskId,required int position,String? commandId,http.Client? client})async{calls.add('move $taskId $position');return newCommandId();}
  @override
  Future<String> pause(RelayConfig config,{required String deviceId,required String workspaceId,String? commandId,http.Client? client})async{calls.add('pause $workspaceId');return newCommandId();}
  @override
  Future<String> resume(RelayConfig config,{required String deviceId,required String workspaceId,String? commandId,http.Client? client})async{calls.add('resume $workspaceId');return newCommandId();}
}

Device pc(Map<String,Object?> queue)=>Device.fromJson({'deviceId':deviceId,'name':'my-pc','online':true,'platform':'win32','providers':const [],
  'remoteControl':true,'workspaces':[{'id':'pygg-test','name':'pygg-test'}],'queues':[queue]});

Future<void> pump(WidgetTester tester,Device d,FakeRemote api)async{
  tester.view.physicalSize=const Size(1080,5000);
  tester.view.devicePixelRatio=2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(overrides:[
    configProvider.overrideWith((ref)=>config),
    devicesProvider.overrideWith((ref)async=>[d]),
    remoteApiProvider.overrideWithValue(api),
  ],child:MaterialApp(home:Scaffold(body:ListView(children:[QueueCard(device:d,workspace:d.workspaces.single)])))));
  await tester.pump();
  await tester.pump(const Duration(milliseconds:600));
}

void main(){
  test('queue commands send exactly the contract bodies',()async{
    final bodies=<Map<String,dynamic>>[];
    final client=MockClient((req)async{final b=jsonDecode(req.body) as Map<String,dynamic>;bodies.add(b);return http.Response(jsonEncode({'commandId':b['commandId']}),202);});
    const api=RemoteApi();
    await api.enqueue(config,deviceId:deviceId,workspaceId:'pygg-test',prompt:'Write docs',client:client);
    await api.cancel(config,deviceId:deviceId,taskId:tid(1),client:client);
    await api.move(config,deviceId:deviceId,taskId:tid(1),position:0,client:client);
    await api.pause(config,deviceId:deviceId,workspaceId:'pygg-test',client:client);
    await api.resume(config,deviceId:deviceId,workspaceId:'pygg-test',client:client);
    Map<String,dynamic> strip(Map<String,dynamic> b)=>{...b}..remove('commandId')..remove('deviceId');
    expect(bodies.map(strip).toList(),[
      {'type':'enqueue','workspaceId':'pygg-test','prompt':'Write docs'},
      {'type':'cancel','taskId':tid(1)},
      {'type':'move','taskId':tid(1),'position':0},
      {'type':'pause','workspaceId':'pygg-test'},
      {'type':'resume','workspaceId':'pygg-test'},
    ]);
    expect(bodies.every((b)=>b['deviceId']==deviceId&&b['commandId'] is String),isTrue);
  });

  test('queues and tasks are validated; bad ones dropped',(){
    final q=WorkspaceQueue.tryParse({'workspaceId':'w','paused':true,'reason':'rate_limited','resumeAt':DateTime.now().millisecondsSinceEpoch,
      'tasks':[task(2,'queued'),task(0,'running'),{'taskId':'bad','position':1,'state':'queued','createdAt':1,'updatedAt':1},task(1,'exploded')]})!;
    expect(q.tasks.map((t)=>t.position),[0,2]);
    final h=WorkspaceQueue.tryParse({'workspaceId':'w','paused':false,'tasks':[
      {...task(5,'queued'),'position':1},{...task(6,'done'),'createdAt':2000,'position':0},{...task(7,'done'),'createdAt':1000,'position':3},{...task(8,'queued'),'position':0}]})!;
    expect(h.tasks.map((t)=>t.taskId),[tid(7),tid(6),tid(8),tid(5)]);
    expect(q.running!.position,0);
    expect(q.queued.single.position,2);
    expect(WorkspaceQueue.tryParse({'workspaceId':'w','paused':true,'reason':'whatever','tasks':const []}),isNull);
    expect(RemoteCommand(commandId:'x',type:'enqueue',createdAt:DateTime(2026),state:'failed',error:'limit').problem,contains('20 tasks'));
    expect(RemoteCommand(commandId:'x',type:'cancel',createdAt:DateTime(2026),state:'failed',error:'unknown_task').problem,contains('already started'));
  });

  testWidgets('paused by the usage limit says when it resumes; Resume sends resume',(tester)async{
    final api=FakeRemote();
    final at=DateTime.now().add(const Duration(minutes:42));
    await pump(tester,pc({'workspaceId':'pygg-test','paused':true,'reason':'rate_limited','resumeAt':at.millisecondsSinceEpoch,'tasks':[task(0,'queued'),task(1,'queued')]}),api);
    expect(find.text('Paused by the Claude usage limit.'),findsOneWidget);
    expect(find.textContaining('Resumes at'),findsOneWidget);
    expect(find.text('2 waiting'),findsOneWidget);
    await tester.tap(find.text('Resume'));
    await tester.pump();
    expect(api.calls,['resume pygg-test']);
  });

  testWidgets('waiting tasks can be moved and removed; running ones cannot',(tester)async{
    final api=FakeRemote();
    await pump(tester,pc({'workspaceId':'pygg-test','paused':false,'reason':null,'resumeAt':null,'tasks':[task(0,'running'),task(1,'queued'),task(2,'queued'),task(3,'done')]}),api);
    expect(find.byTooltip('Move up'),findsNWidgets(2));
    final ups=tester.widgetList<IconButton>(find.widgetWithIcon(IconButton,Icons.arrow_upward_rounded)).toList();
    expect(ups.first.onPressed,isNull);
    await tester.tap(find.widgetWithIcon(IconButton,Icons.arrow_upward_rounded).last);
    await tester.pump(const Duration(milliseconds:300));
    await tester.tap(find.widgetWithIcon(IconButton,Icons.arrow_downward_rounded).first);
    await tester.pump(const Duration(milliseconds:300));
    await tester.tap(find.byTooltip('Remove from queue').first);
    await tester.pump(const Duration(milliseconds:300));
    expect(api.calls,['move ${tid(2)} 0','move ${tid(1)} 1','cancel ${tid(1)}']);
    await tester.tap(find.text('Pause'));
    await tester.pump(const Duration(milliseconds:300));
    expect(api.calls.last,'pause pygg-test');
  });

  testWidgets('Add task enqueues the prompt',(tester)async{
    final api=FakeRemote();
    await pump(tester,pc({'workspaceId':'pygg-test','paused':false,'reason':null,'resumeAt':null,'tasks':const []}),api);
    expect(find.textContaining('Queue empty'),findsOneWidget);
    expect(find.text('Pause'),findsOneWidget,reason:'pause first, then line tasks up');
    await tester.tap(find.text('Add to queue'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField),'Refactor the parser');
    await tester.pump();
    await tester.tap(find.text('Add to queue').last);
    await tester.pumpAndSettle();
    expect(api.calls,['enqueue pygg-test Refactor the parser']);
  });

  testWidgets('approval from Codex says who is asking',(tester)async{
    final now=DateTime.now().millisecondsSinceEpoch;
    final a=Approval.tryParse({'approvalId':'3f2b8c1e-9d4a-4c6b-8e2f-1a2b3c4d5e6f','sessionKey':'f'*64,'tool':'shell','summary':'npm test','provider':'codex',
      'createdAt':now,'expiresAt':now+300000})!;
    expect(a.providerLabel,'Codex');
    final d=Device(id:deviceId,name:'my-pc',online:true,platform:'win32',providers:const {},approvals:[a]);
    await tester.pumpWidget(ProviderScope(overrides:[configProvider.overrideWith((ref)=>config)],
      child:MaterialApp(home:Scaffold(body:ListView(children:[ApprovalCard(device:d,approval:a,showSession:true)])))));
    await tester.pump();
    expect(find.text('Codex wants to run this'),findsOneWidget);
    expect(find.text('Codex · my-pc'),findsOneWidget);
    expect(Approval.tryParse({'approvalId':'3f2b8c1e-9d4a-4c6b-8e2f-1a2b3c4d5e6f','sessionKey':'f'*64,'tool':'shell','summary':'','provider':'Not An Id!','createdAt':now,'expiresAt':now+1})!.provider,isNull,reason:'malformed provider ids are dropped');
  });
}
