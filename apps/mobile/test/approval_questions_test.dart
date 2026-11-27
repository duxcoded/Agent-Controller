import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/activity.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/notifications/notifications.dart';
import 'package:pygg_sync/features/sessions/observed_session_detail.dart';

final key=List.filled(64,'d').join();
const approvalId='7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
const deviceId='0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
final config=RelayConfig('https://sync.example.com',List.filled(64,'a').join());

Map<String,Object> q(String question,{String header='',bool multi=false,List<String> labels=const ['Yes','No']})=>{
  'question':question,'header':header,'multiSelect':multi,
  'options':[for(final l in labels){'label':l,'description':l=='Yes'?'Go ahead':''}],
};

Map<String,Object> raw(List<Object> questions)=>{
  'approvalId':approvalId,'sessionKey':key,'tool':'AskUserQuestion','summary':'','questions':questions,
  'createdAt':DateTime.now().millisecondsSinceEpoch,'expiresAt':DateTime.now().add(const Duration(minutes:4)).millisecondsSinceEpoch,
};

class FakeApi extends ApprovalApi {
  final calls=<(bool,Map<String,String>?)>[];
  @override
  Future<void> decide(RelayConfig config,{required String deviceId,required String approvalId,required bool allow,Map<String,String>? answers,Approval? approval,String? remember,http.Client? client})async{
    calls.add((allow,answers));
  }
}

Future<void> pump(WidgetTester tester,Approval approval,FakeApi api)async{
  tester.view.physicalSize=const Size(1080,8000);
  tester.view.devicePixelRatio=2.75;
  addTearDown(tester.view.reset);
  final s=ObservedSession.fromJson({'sessionKey':key,'status':'waiting_input','lastKnownStatus':'waiting_input','freshness':'observed',
    'lastObservedAt':DateTime.now().millisecondsSinceEpoch,'source':'official_hook','pendingCount':1,'provider':'claude-code','project':'PyggSync'});
  final device=Device(id:deviceId,name:'my-pc',online:true,platform:'win32',providers:const {},sessions:[s],approvals:[approval],away:const AwayState(on:true));
  await tester.pumpWidget(ProviderScope(overrides:[
    configProvider.overrideWith((ref)=>config),
    devicesProvider.overrideWith((ref)async=>[device]),
    approvalApiProvider.overrideWithValue(api),
  ],child:MaterialApp(home:ObservedSessionDetailPage(deviceId:deviceId,sessionKey:key,initialTab:1))));
  await tester.pump();
  await tester.pump(const Duration(milliseconds:600));
}

void main(){
  test('questions parse only when they can be answered exactly',(){
    final ok=Approval.tryParse(raw([q('Ship it?',header:'Release'),q('Which checks?',multi:true,labels:['Lint','Tests','Build'])]))!;
    expect(ok.isQuestion,isTrue);
    expect(ok.questions!.length,2);
    expect(ok.questions![1].answerFor({'Build','Lint'}),'Lint, Build');
    for(final bad in [
      raw([]),
      raw([q('a'),q('b'),q('c'),q('d'),q('e')]),
      raw([q('Pick',labels:['a, b','c'])]),
      raw([q('Pick',labels:['1','2','3','4','5','6','7'])]),
      raw([q('Pick',labels:['same','same'])]),
      raw([q('Same?'),q('Same?')]),
      raw([q('x'*201)]),
      raw([{'question':'No options','header':'','multiSelect':false,'options':[]}]),
    ]){
      expect(Approval.tryParse(bad),isNull,reason:jsonEncode(bad['questions']));
    }
    expect(Approval.tryParse({...raw([q('ok')])}..remove('questions')),isNull);
    final plain=Approval.tryParse({...raw([]),'tool':'Bash','summary':'ls'}..remove('questions'))!;
    expect(plain.isQuestion,isFalse);
  });

  test('answers go in the decide body; invalid_answers is reported',()async{
    late Map<String,dynamic> body;
    final ok=MockClient((req)async{body=jsonDecode(req.body) as Map<String,dynamic>;return http.Response('{"ok":true}',200);});
    await const ApprovalApi().decide(config,deviceId:deviceId,approvalId:approvalId,allow:true,answers:{'Ship it?':'Yes'},client:ok);
    expect(body,{'deviceId':deviceId,'approvalId':approvalId,'behavior':'allow','answers':{'Ship it?':'Yes'}});
    await const ApprovalApi().decide(config,deviceId:deviceId,approvalId:approvalId,allow:false,answers:{'Ship it?':'Yes'},client:ok);
    expect(body.containsKey('answers'),isFalse);
    final bad=MockClient((_)async=>http.Response('{"error":"invalid_answers"}',400));
    await expectLater(const ApprovalApi().decide(config,deviceId:deviceId,approvalId:approvalId,allow:true,answers:const {},client:bad),
      throwsA(isA<ApprovalFailure>().having((e)=>e.message,'message',contains('did not accept'))));
  });

  testWidgets('question card sends exact answers once every question has a pick',(tester)async{
    final api=FakeApi();
    await pump(tester,Approval.tryParse(raw([q('Ship it?',header:'Release'),q('Which checks?',multi:true,labels:['Lint','Tests','Build'])]))!,api);
    expect(find.text('Claude asks: Release'),findsOneWidget);
    expect(find.text('Go ahead'),findsWidgets);
    expect(find.text('Allow'),findsNothing);
    FilledButton send()=>tester.widget<FilledButton>(find.widgetWithText(FilledButton,'Send answers'));
    expect(send().onPressed,isNull);
    await tester.tap(find.text('No'));
    await tester.tap(find.text('Yes'));
    await tester.tap(find.text('Build'));
    await tester.tap(find.text('Lint'));
    await tester.pump();
    expect(send().onPressed,isNotNull);
    await tester.ensureVisible(find.text('Send answers'));
    await tester.pump(const Duration(milliseconds:400));
    await tester.tap(find.text('Send answers'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds:300));
    expect(api.calls.length,1);
    expect(api.calls.single.$1,isTrue);
    expect(api.calls.single.$2,{'Ship it?':'Yes','Which checks?':'Lint, Build'});
    expect(find.text('Answers sent, waiting for my-pc to pick them up'),findsOneWidget);
  });

  testWidgets('Answer on PC denies without answers',(tester)async{
    final api=FakeApi();
    await pump(tester,Approval.tryParse(raw([q('Ship it?')]))!,api);
    expect(find.text('Claude asks: Ship it?'),findsOneWidget);
    await tester.tap(find.text('Answer on PC'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds:300));
    expect(api.calls,[(false,null)]);
    expect(find.text('Left for you to answer on my-pc'),findsOneWidget);
  });

  test('PC went offline is attention only when agents were active',(){
    ActivityEntry e(Object? active)=>ActivityEntry.fromJson({'id':1,'deviceId':deviceId,'deviceName':'my-pc','kind':'device_offline',
      'receivedAt':DateTime.now().millisecondsSinceEpoch,'lastSeen':DateTime.now().millisecondsSinceEpoch,'active':active});
    expect(activityHeadline(e(2)),'PC went offline');
    expect(e(2).title,'PC went offline');
    expect(needsAttention(e(2)),isTrue);
    expect(needsAttention(e(0)),isFalse);
    expect(needsAttention(e(null)),isFalse);
    expect(e(-1).active,isNull);
  });
}
