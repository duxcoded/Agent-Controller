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
import 'package:pygg_sync/features/sessions/project_widgets.dart';
import 'package:pygg_sync/features/sessions/sessions.dart';
import 'package:pygg_sync/features/projects/projects.dart';

final config=RelayConfig('https://sync.example.com',List.filled(64,'a').join());
const deviceId='0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
const projectId='0123456789abcdef';
final now=DateTime.now().millisecondsSinceEpoch;

Map<String,Object?> projectJson({String? branch='main',List<Object?>? files,Object? check})=>{
  'projectId':projectId,'name':'PyggSync','branch':branch,'ahead':2,'behind':1,'moreFiles':3,'updatedAt':now,
  'files':files??[
    {'path':'apps/mobile/lib/main.dart','status':'M','added':12,'deleted':3},
    {'path':'docs/new.md','status':'A','added':40,'deleted':0},
    {'path':'assets/logo.png','status':'M','added':null,'deleted':null},
  ],
  'lastCheck':check??{'kind':'test','tool':'cargo','passed':57,'failed':0,'ok':true,'at':now-180000},
};

Map<String,Object?> session(String key,String project)=>{'sessionKey':key,'status':'running','lastKnownStatus':'running','freshness':'observed',
  'lastObservedAt':now,'source':'official_hook','pendingCount':0,'provider':'claude-code','project':project};

Device device({List<Object?> projects=const [],List<Object?> sessions=const []})=>Device.fromJson({'deviceId':deviceId,'name':'studio','online':true,'platform':'win32',
  'providers':const [],'projects':projects,'sessions':sessions});

class FakeDiff extends RemoteApi {
  FakeDiff(this.answers);
  final List<DiffResult?> answers;
  final requests=<String>[];
  int polls=0;
  @override
  Future<String> diff(RelayConfig config,{required String deviceId,required String projectId,required String file,String? commandId,http.Client? client})async{requests.add('$projectId $file');return '11111111-1111-4111-8111-111111111111';}
  @override
  Future<DiffResult?> fetchDiff(RelayConfig config,String commandId,{String? deviceId,http.Client? client})async{final a=answers[polls.clamp(0,answers.length-1)];polls++;return a;}
}

Future<void> pump(WidgetTester tester,Widget home,{List<Device> devices=const [],RemoteApi? api})async{
  tester.view.physicalSize=const Size(1080,5000);
  tester.view.devicePixelRatio=2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(overrides:[
    configProvider.overrideWith((ref)=>config),
    devicesProvider.overrideWith((ref)async=>devices),
    if(api!=null) remoteApiProvider.overrideWithValue(api),
  ],child:MaterialApp(home:home)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds:600));
}

void main(){
  test('folders of one repo show as one project with the newest check',(){
    Project p(String id,String name,int ageMin,{int? checkAgeMin,List<Object?>? files})=>Project.tryParse({...projectJson(files:files,check:checkAgeMin==null?null:{'kind':'build','tool':'tsc','ok':true,'at':now-checkAgeMin*60000}),'projectId':id,'name':name,'updatedAt':now-ageMin*60000})!;
    final merged=mergeSameRepo([
      p('0000000000000001','agent',90,checkAgeMin:400),
      p('0000000000000002','src',2,checkAgeMin:500),
      p('0000000000000003','PyggSync',5,checkAgeMin:120),
      p('0000000000000004','desktop-ui',30,checkAgeMin:20),
      p('0000000000000006','PyggSync',45,checkAgeMin:600),
      p('0000000000000005','pygg-test',1,checkAgeMin:900,files:[{'path':'math.js','status':'M','added':3,'deleted':0}]),
    ]);
    expect(merged.map((p)=>p.name),['PyggSync','pygg-test'],reason:'the name most entries share names the repo, even when an old subfolder entry is newer');
    expect(merged.first.lastCheck!.tool,'tsc');
    expect(DateTime.now().difference(merged.first.lastCheck!.at).inMinutes,closeTo(20,1),reason:'the newest check of the group');
  });

  test('projects parse strictly; unsafe paths and bad checks are dropped',(){
    final d=device(projects:[projectJson(files:[
      {'path':'ok.txt','status':'M','added':1,'deleted':1},
      {'path':'../escape','status':'M'},{'path':'/abs','status':'M'},{'path':'win\\path','status':'M'},{'path':'x','status':'Z'},
    ],check:{'kind':'lint','tool':'x','ok':true,'at':now}),{'projectId':'NOTHEX','name':'x','updatedAt':now}]);
    expect(d.projects.length,1);
    final p=d.projects.single;
    expect(p.files.map((f)=>f.path),['ok.txt']);
    expect(p.lastCheck,isNull);
    expect(p.changedCount,4);
    final plain=Project.tryParse(projectJson(branch:null))!;
    expect(plain.isGit,isFalse);
    expect(CheckResult.tryParse({'kind':'test','tool':'cargo','passed':57,'failed':0,'ok':true,'at':now})!.summary,'57 passed');
    expect(CheckResult.tryParse({'kind':'test','tool':'npm','passed':null,'failed':2,'ok':false,'at':now})!.summary,'2 failed');
    expect(CheckResult.tryParse({'kind':'build','tool':'cargo','passed':null,'failed':null,'ok':false,'at':now})!.summary,'Build failed');
  });

  test('diff command body and polling answers',()async{
    late Map<String,dynamic> body;
    final post=MockClient((req)async{body=jsonDecode(req.body) as Map<String,dynamic>;return http.Response(jsonEncode({'commandId':body['commandId']}),202);});
    final id=await const RemoteApi().diff(config,deviceId:deviceId,projectId:projectId,file:'docs/new.md',client:post);
    expect({...body}..remove('commandId'),{'deviceId':deviceId,'type':'diff','projectId':projectId,'file':'docs/new.md'});
    var status=404;var payload='{"error":"not_ready"}';
    final get=MockClient((req)async{expect(req.method,'GET');expect(req.url.path,'/v1/diffs/$id');return http.Response(payload,status);});
    expect(await const RemoteApi().fetchDiff(config,id,client:get),isNull);
    status=200;payload=jsonEncode({'file':'docs/new.md','text':'+hello','truncated':true});
    final d=(await const RemoteApi().fetchDiff(config,id,client:get))!;
    expect(d.text,'+hello');
    expect(d.truncated,isTrue);
    status=410;payload='{"error":"expired"}';
    await expectLater(const RemoteApi().fetchDiff(config,id,client:get),throwsA(isA<ApprovalFailure>().having((e)=>e.message,'m',contains('expired'))));
  });

  testWidgets('Projects tab lists each project under its PC with git stats and session counts',(tester)async{
    await pump(tester,const ProjectsPage(),devices:[device(projects:[projectJson()],sessions:[session('a'*64,'PyggSync'),session('b'*64,'scratch')])]);
    expect(find.text('STUDIO · ONLINE'),findsOneWidget);
    expect(find.text('PyggSync'),findsOneWidget);
    expect(find.text('main'),findsOneWidget);
    expect(find.text('↑2'),findsOneWidget);
    expect(find.text('↓1'),findsOneWidget);
    expect(find.text('6 files changed'),findsOneWidget);
    expect(find.text('+52'),findsOneWidget);
    expect(find.text('−3'),findsOneWidget);
    expect(find.textContaining('57 passed · cargo · 3m ago'),findsOneWidget);
    expect(find.text('1 running'),findsOneWidget);
  });

  testWidgets('Sessions tab is one list in sections by state',(tester)async{
    await pump(tester,const SessionsPage(),devices:[device(projects:[projectJson()],sessions:[session('a'*64,'PyggSync'),session('b'*64,'scratch')])]);
    expect(find.text('RUNNING'),findsOneWidget);
    expect(find.text('PyggSync'),findsOneWidget);
    expect(find.text('scratch'),findsOneWidget);
    expect(find.text('main'),findsNothing);
  });

  testWidgets('project screen lists files; tapping one shows its diff',(tester)async{
    final api=FakeDiff([null,const DiffResult(file:'docs/new.md',text:'diff --git a/docs/new.md b/docs/new.md\n@@ -0,0 +1,2 @@\n+hello\n-bye',truncated:true)]);
    await pump(tester,const ProjectPage(deviceId:deviceId,projectId:projectId),devices:[device(projects:[projectJson()])],api:api);
    expect(find.text('Changed files · 6'),findsOneWidget);
    expect(find.text('new.md'),findsOneWidget);
    expect(find.text('binary'),findsOneWidget);
    expect(find.text('new'),findsNothing);
    expect(find.text('and 3 more files not listed'),findsOneWidget);
    await tester.tap(find.text('new.md'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds:400));
    expect(find.text('Asking the PC for this diff…'),findsOneWidget);
    await tester.pump(const Duration(milliseconds:1600));
    await tester.pump(const Duration(milliseconds:1600));
    expect(api.requests,['$projectId docs/new.md']);
    expect(find.text('+hello'),findsOneWidget);
    expect(find.text('-bye'),findsOneWidget);
    expect(find.textContaining('truncated'),findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
  });

  test('check_finished wording and attention',(){
    ActivityEntry e(bool ok,String check)=>ActivityEntry.tryParse({'id':1,'deviceId':deviceId,'kind':'check_finished','receivedAt':now,'checkKind':check,'tool':'cargo','ok':ok})!;
    expect(activityHeadline(e(true,'test')),'Tests passed (cargo)');
    expect(activityHeadline(e(false,'build')),'Build failed (cargo)');
    expect(needsAttention(e(false,'test')),isTrue);
    expect(needsAttention(e(true,'test')),isFalse);
    expect(agoText(DateTime.now().subtract(const Duration(minutes:3))),'3m ago');
  });
}
