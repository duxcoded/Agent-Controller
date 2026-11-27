import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/features/sessions/observed_session_card.dart';
import 'package:pygg_sync/features/sessions/observed_sessions.dart';
import 'package:pygg_sync/shared/components.dart';

Map<String,dynamic> json(String status,{Object? project,Object? activity,String freshness='observed',int pending=0})=>{
  'sessionKey':'abcdef1234','status':status,'lastKnownStatus':status,'freshness':freshness,
  'lastObservedAt':DateTime(2026,11,25,14,5).millisecondsSinceEpoch,'source':'official_hook','pendingCount':pending,
  'provider':'claude-code','host':'terminal',
  if(project!=null)'project':project,if(activity!=null)'activity':activity,
};

void main(){
  test('project and activity are read only when they pass the protocol rules',(){
    final ok=ObservedSession.fromJson(json('running',project:'PyggSync',activity:'mcp:github'));
    expect(ok.project,'PyggSync');
    expect(ok.activity,'mcp:github');
    expect(ok.title,'PyggSync');
    for(final bad in ['', '   ', 'C:\\work\\repo', 'src/app', 'a'*65, 'tab\there', 42]){
      expect(ObservedSession.fromJson(json('running',project:bad)).project,isNull,reason:'$bad');
    }
    for(final bad in ['Edit file', 'rm -rf /', 'a'*65, '', 'é', 7]){
      expect(ObservedSession.fromJson(json('running',activity:bad)).activity,isNull,reason:'$bad');
    }
  });

  test('older agents without the fields fall back to the provider name',(){
    final s=ObservedSession.fromJson(json('running'));
    expect(s.title,'Claude Code');
    expect(s.activityLabel,isNull);
  });

  test('activity is shown only while a fresh observation says running',(){
    expect(ObservedSession.fromJson(json('running',activity:'Edit')).activityLabel,'Using Edit');
    expect(ObservedSession.fromJson(json('idle',activity:'Edit')).activityLabel,isNull);
    expect(ObservedSession.fromJson(json('running',activity:'Edit',freshness:'stale')).activityLabel,isNull);
  });

  test('settled observed states report last active time; stale ones do not',(){
    expect(ObservedSession.fromJson(json('idle')).settled,isTrue);
    expect(ObservedSession.fromJson(json('waiting_approval',pending:1)).settled,isTrue);
    expect(ObservedSession.fromJson(json('idle',freshness:'stale')).settled,isFalse);
    expect(ObservedSession.fromJson(json('running')).settled,isFalse);
    expect(clockTime(DateTime(2026,11,25,14,5),now:DateTime(2026,11,25,18)),'14:05');
    expect(clockTime(DateTime(2026,11,24,14,5),now:DateTime(2026,11,25,18)),'Yesterday 14:05');
    expect(clockTime(DateTime(2026,11,23,14,5),now:DateTime(2026,11,25,18)),'2026-11-23 14:05');
  });

  test('waiting sessions sort before running ones',(){
    final device=Device(id:'pc',name:'PC',online:true,platform:'win32',providers:const {},sessions:[
      ObservedSession.fromJson(json('running',project:'A')),
      ObservedSession.fromJson({...json('waiting_approval',project:'B',pending:1),'sessionKey':'w1'}),
    ]);
    expect(observedRows([device]).first.$2.project,'B');
  });

  testWidgets('card shows project title, provider subtitle and current tool',(tester)async{
    final device=Device(id:'pc',name:'my-pc',online:true,platform:'win32',providers:const {},sessions:const []);
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:ListView(children:[
      ObservedSessionCard(device:device,session:ObservedSession.fromJson(json('running',project:'PyggSync',activity:'Edit'))),
      ObservedSessionCard(device:device,session:ObservedSession.fromJson({...json('waiting_input',project:'Docs',pending:1),'sessionKey':'w2'})),
    ]))));
    expect(find.text('PyggSync'),findsOneWidget);
    expect(find.text('Claude Code'),findsNWidgets(2));
    expect(find.text('my-pc'),findsNWidgets(2));
    expect(find.text('Needs you'),findsOneWidget);
    expect(find.text('Using '),findsOneWidget);
    expect(find.text('Edit'),findsOneWidget);
    expect(find.text('Waiting for your reply'),findsOneWidget);
    expect(find.textContaining('Last active'),findsOneWidget);
  });

  testWidgets('card says Needs your approval when the PC forwarded a request',(tester)async{
    final k=List.filled(64,'c').join();
    final now=DateTime.now().millisecondsSinceEpoch;
    final approval=Approval.tryParse({'approvalId':'3f2b8c1e-9d4a-4c6b-8e2f-1a2b3c4d5e6f','sessionKey':k,'tool':'Bash','summary':'',
      'createdAt':now,'expiresAt':now+300000})!;
    final s=ObservedSession.fromJson({...json('waiting_approval',project:'PyggSync',pending:1),'sessionKey':k});
    final device=Device(id:'pc',name:'my-pc',online:true,platform:'win32',providers:const {},sessions:[s],approvals:[approval]);
    await tester.pumpWidget(MaterialApp(home:Scaffold(body:ListView(children:[ObservedSessionCard(device:device,session:s)]))));
    expect(find.text('Needs your approval · Bash'),findsOneWidget);
    expect(find.textContaining('monitor-only'),findsNothing);
  });
}
