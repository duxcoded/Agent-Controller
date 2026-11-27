import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/tasks/tasks.dart';

final config=RelayConfig('https://sync.example.com',List.filled(64,'a').join());
const deviceId='0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
const managedId='9c8b7a6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d';

ManagedSession managed(String status,{String msg='Done. Created:\n```dart\nvoid main(){}\n```\nAll tests pass.'})=>ManagedSession.tryParse({
  'managedId':managedId,'workspaceId':'pyggsync','sessionKey':List.filled(64,'e').join(),'status':status,'activity':status=='running'?'Edit':null,
  'lastMessage':msg,'startedAt':DateTime.now().millisecondsSinceEpoch-60000,'updatedAt':DateTime.now().millisecondsSinceEpoch,
})!;

Device pc({bool rc=true,List<ManagedSession> sessions=const [],List<RemoteCommand> commands=const []})=>Device(
  id:deviceId,name:'my-pc',online:true,platform:'win32',providers:const {},remoteControl:rc,
  workspaces:rc?const [Workspace(id:'pyggsync',name:'PyggSync'),Workspace(id:'docs',name:'docs')]:const [],managed:sessions,commands:commands);

class FakeRemote extends RemoteApi {
  final calls=<Map<String,String>>[];
  @override
  Future<String> start(RelayConfig config,{required String deviceId,required String workspaceId,required String prompt,String agent='claude-code',String? commandId,http.Client? client})async{
    calls.add({'type':'start','workspaceId':workspaceId,'prompt':prompt});return newCommandId();
  }
  @override
  Future<String> prompt(RelayConfig config,{required String deviceId,required String managedId,required String prompt,String? commandId,http.Client? client})async{
    calls.add({'type':'prompt','managedId':managedId,'prompt':prompt});return newCommandId();
  }
  @override
  Future<String> stop(RelayConfig config,{required String deviceId,required String managedId,String? commandId,http.Client? client})async{
    calls.add({'type':'stop','managedId':managedId});return newCommandId();
  }
}

Future<void> pump(WidgetTester tester,{RelayConfig? cfg,List<Device> devices=const [],bool preview=false,FakeRemote? api}) async {
  tester.view.physicalSize=const Size(1080,6000);
  tester.view.devicePixelRatio=2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(overrides:[
    previewProvider.overrideWith((ref)=>preview),
    configProvider.overrideWith((ref)=>cfg),
    devicesProvider.overrideWith((ref)async=>devices),
    if(api!=null) remoteApiProvider.overrideWithValue(api),
  ],child:const MaterialApp(home:Scaffold(body:TasksPage()))));
  await tester.pump();
  await tester.pump(const Duration(milliseconds:600));
}

void main(){
  test('start sends exactly the contract body with a fresh uuid v4',()async{
    late Map<String,dynamic> body;
    final client=MockClient((req)async{
      expect(req.url.path,'/v1/commands');
      body=jsonDecode(req.body) as Map<String,dynamic>;
      return http.Response(jsonEncode({'commandId':body['commandId']}),202);
    });
    final id=await const RemoteApi().start(config,deviceId:deviceId,workspaceId:'pyggsync',prompt:'Add tests',client:client);
    expect(RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$').hasMatch(id),isTrue);
    expect(body,{'deviceId':deviceId,'commandId':id,'type':'start','workspaceId':'pyggsync','prompt':'Add tests'});
    await const RemoteApi().stop(config,deviceId:deviceId,managedId:managedId,client:client);
    expect(body.keys.toSet(),{'deviceId','commandId','type','managedId'});
    expect(body['type'],'stop');
    await const RemoteApi().prompt(config,deviceId:deviceId,managedId:managedId,prompt:'Next',client:client);
    expect(body['type'],'prompt');
    expect(body['prompt'],'Next');
  });

  test('command errors become plain messages; bad prompts never leave the phone',()async{
    for(final (status,err,text) in [(403,'remote_control_off','Remote control is off'),(404,'unknown_target','no longer available'),(409,'duplicate','already sent'),(429,'queue_full','too many commands')]){
      final client=MockClient((_)async=>http.Response(jsonEncode({'error':err}),status));
      await expectLater(const RemoteApi().stop(config,deviceId:deviceId,managedId:managedId,client:client),
        throwsA(isA<ApprovalFailure>().having((e)=>e.message,'message',contains(text))));
    }
    var called=false;
    final client=MockClient((_)async{called=true;return http.Response('{}',202);});
    await expectLater(const RemoteApi().start(config,deviceId:deviceId,workspaceId:'w',prompt:'   ',client:client),throwsA(isA<ApprovalFailure>()));
    await expectLater(const RemoteApi().start(config,deviceId:deviceId,workspaceId:'w',prompt:'x'*4001,client:client),throwsA(isA<ApprovalFailure>()));
    expect(called,isFalse);
  });

  test('remote-control fields are validated; bad entries dropped',(){
    final d=Device.fromJson({'deviceId':deviceId,'name':'pc','online':true,'platform':'win32','providers':const [],'remoteControl':true,
      'workspaces':[{'id':'pyggsync','name':'PyggSync'},{'id':'Bad Id','name':'x'},{'id':'p2','name':'a/b'}],
      'managed':[{'managedId':managedId,'workspaceId':'pyggsync','sessionKey':null,'status':'starting','activity':null,'lastMessage':'','startedAt':1,'updatedAt':2},
        {'managedId':'nope','workspaceId':'pyggsync','status':'running','startedAt':1,'updatedAt':2},
        {'managedId':managedId,'workspaceId':'pyggsync','status':'exploded','startedAt':1,'updatedAt':2}],
      'commands':[{'commandId':managedId,'type':'start','createdAt':1,'state':'failed','error':'limit','managedId':null},{'commandId':managedId,'type':'rm','createdAt':1,'state':'done'}]});
    expect(d.remoteControl,isTrue);
    expect(d.workspaces.map((w)=>w.id),['pyggsync']);
    expect(d.managed.length,1);
    expect(d.managed.single.canStop,isTrue);
    expect(d.commands.single.problem,contains('maximum of 4'));
    final old=Device.fromJson({'deviceId':deviceId,'name':'pc','online':true,'platform':'win32','providers':const []});
    expect(old.remoteControl,isFalse);
    expect(old.managed,isEmpty);
  });

  testWidgets('unpaired phone is asked to pair',(tester)async{
    await pump(tester);
    expect(find.text('This phone is not paired'),findsOneWidget);
    expect(find.text('Run a task now'),findsNothing);
  });

  testWidgets('remote control off explains where to turn it on and offers no controls',(tester)async{
    await pump(tester,cfg:config,devices:[pc(rc:false)]);
    expect(find.textContaining('Remote control is off on my-pc'),findsOneWidget);
    expect(find.text('Run a task now'),findsNothing);
    expect(find.text('Stop'),findsNothing);
  });

  testWidgets('New task picks a folder and sends the prompt',(tester)async{
    final api=FakeRemote();
    await pump(tester,cfg:config,devices:[pc()],api:api);
    expect(find.text('Run Claude Code from here'),findsOneWidget);
    await tester.tap(find.text('Run a task now'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip,'docs'));
    await tester.enterText(find.byType(TextField),'Fix the typo in README');
    await tester.pump();
    await tester.tap(find.text('Run on my-pc'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds:400));
    expect(api.calls,[{'type':'start','workspaceId':'docs','prompt':'Fix the typo in README'}]);
  });

  testWidgets('running session shows its reply with code and can be stopped after confirming',(tester)async{
    final api=FakeRemote();
    await pump(tester,cfg:config,devices:[pc(sessions:[managed('running')])],api:api);
    expect(find.text('1 task running'),findsOneWidget);
    expect(find.text('PyggSync'),findsWidgets);
    expect(find.text('Running'),findsOneWidget);
    expect(find.text('void main(){}'),findsOneWidget);
    expect(find.text('Continue'),findsNothing);
    await tester.tap(find.text('Stop'));
    await tester.pump(const Duration(milliseconds:300));
    expect(find.text('Stop this session?'),findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton,'Stop'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds:300));
    expect(api.calls,[{'type':'stop','managedId':managedId}]);
    expect(find.text('Sent, waiting for my-pc'),findsOneWidget);
  });

  testWidgets('finished session can be continued with a new prompt',(tester)async{
    final api=FakeRemote();
    await pump(tester,cfg:config,devices:[pc(sessions:[managed('idle')])],api:api);
    expect(find.text('Done'),findsOneWidget);
    expect(find.text('Stop'),findsNothing);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField),'Now update the docs');
    await tester.pump();
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();
    expect(api.calls,[{'type':'prompt','managedId':managedId,'prompt':'Now update the docs'}]);
  });

  testWidgets('failed command is explained in plain words',(tester)async{
    await pump(tester,cfg:config,devices:[pc(commands:[RemoteCommand(commandId:managedId,type:'start',createdAt:DateTime.now(),state:'failed',error:'busy')])]);
    expect(find.textContaining('still working on the previous prompt'),findsOneWidget);
  });

  testWidgets('design preview queue stays labelled and local',(tester)async{
    await pump(tester,preview:true);
    expect(find.text('Design preview · sample data only. No remote actions.'),findsOneWidget);
    expect(find.text('Up next · 3'),findsOneWidget);
    await tester.tap(find.text('Pause'));
    await tester.pump();
    expect(find.text('Paused'),findsOneWidget);
  });

  testWidgets('a typed prompt survives closing the New task sheet',(tester)async{
    await pump(tester,cfg:config,devices:[pc()],api:FakeRemote());
    await tester.tap(find.text('Run a task now'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField),'Half-written idea');
    await tester.pump();
    await tester.tapAt(const Offset(20,20));
    await tester.pumpAndSettle();
    expect(find.byType(TextField),findsNothing);
    await tester.tap(find.text('Run a task now'));
    await tester.pumpAndSettle();
    expect(find.text('Half-written idea'),findsOneWidget);
  });

  testWidgets('empty queues share one compact list with Add to queue and no Pause',(tester)async{
    await pump(tester,cfg:config,devices:[pc()]);
    expect(find.text('Queues'),findsOneWidget);
    expect(find.text('Queue empty'),findsNWidgets(2));
    expect(find.text('Add to queue'),findsNWidgets(2));
    expect(find.text('Pause'),findsNothing);
  });
}
