import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/sessions/observed_session_detail.dart';

final key=List.filled(64,'a').join();
const approvalId='3f2b8c1e-9d4a-4c6b-8e2f-1a2b3c4d5e6f';

ObservedSession session(String status,{String? activity,String freshness='observed',int pending=0})=>ObservedSession.fromJson({
  'sessionKey':key,'status':status,'lastKnownStatus':status,'freshness':freshness,
  'lastObservedAt':DateTime.now().subtract(const Duration(minutes:3)).millisecondsSinceEpoch,'source':'official_hook','pendingCount':pending,
  'provider':'claude-code','host':'terminal','project':'PyggSync',
  if(activity!=null)'activity':activity,
});

Approval approval({Duration left=const Duration(minutes:4)})=>Approval.tryParse({
  'approvalId':approvalId,'sessionKey':key,'tool':'Bash','summary':'npm test -- --watch=false',
  'createdAt':DateTime.now().millisecondsSinceEpoch-60000,'expiresAt':DateTime.now().add(left).millisecondsSinceEpoch,
})!;

class FakeApi extends ApprovalApi {
  FakeApi({this.fail});
  final ApprovalFailure? fail;
  final calls=<(String,String,bool)>[];
  Map<String,String>? answers;
  @override
  Future<void> decide(RelayConfig config,{required String deviceId,required String approvalId,required bool allow,Map<String,String>? answers,Approval? approval,String? remember,http.Client? client})async{
    calls.add((deviceId,approvalId,allow));
    this.answers=answers;
    if(fail!=null)throw fail!;
  }
}

Future<void> pump(WidgetTester tester,ObservedSession s,{List<Approval> approvals=const [],AwayState? away,FakeApi? api}) async {
  tester.view.physicalSize=const Size(1080,5000);
  tester.view.devicePixelRatio=2.75;
  addTearDown(tester.view.reset);
  final device=Device(id:'d1',name:'my-pc',online:true,platform:'win32',providers:const {},sessions:[s],collectorEnabled:true,approvals:approvals,away:away);
  await tester.pumpWidget(ProviderScope(overrides:[
    configProvider.overrideWith((ref)=>const RelayConfig('https://relay.example','t')),
    devicesProvider.overrideWith((ref)async=>[device]),
    if(api!=null) approvalApiProvider.overrideWithValue(api),
  ],child:MaterialApp(home:ObservedSessionDetailPage(deviceId:'d1',sessionKey:key,initialTab:1))));
  await tester.pump();
  await tester.pump(const Duration(milliseconds:600));
}

void expectNoAgentControls(){
  for(final label in ['Stop','Pause','Resume','Approve']){
    expect(find.text(label),findsNothing);
  }
}

void main(){
  testWidgets('waiting session without a forwarded request says where to answer it',(tester)async{
    await pump(tester,session('waiting_approval',pending:1),away:const AwayState(on:false));
    expect(find.text('PyggSync'),findsWidgets);
    expect(find.text('Asking for permission to continue'),findsOneWidget);
    expect(find.text('Answer it on my-pc, or turn on Away for that PC to approve from this phone.'),findsOneWidget);
    expect(find.text('Last active'),findsOneWidget);
    expect(find.text('1'),findsOneWidget);
    expect(find.text('Allow'),findsNothing);
    expect(find.text('Deny'),findsNothing);
    expectNoAgentControls();
  });

  testWidgets('running session shows the current tool',(tester)async{
    await pump(tester,session('running',activity:'Edit'));
    expect(find.text('Using '),findsOneWidget);
    expect(find.text('last reported'),findsNothing);
  });

  testWidgets('idle session marks the tool as last reported',(tester)async{
    await pump(tester,session('idle',activity:'Edit'));
    expect(find.text('Using '),findsNothing);
    expect(find.text('Edit'),findsOneWidget);
    expect(find.text('last reported'),findsOneWidget);
  });

  testWidgets('stale session does not claim a pending count',(tester)async{
    await pump(tester,session('running',freshness:'stale',activity:'Edit'));
    expect(find.text('—'),findsOneWidget);
    expect(find.text('unknown while stale'),findsOneWidget);
    expect(find.text('Using '),findsNothing);
  });

  testWidgets('forwarded request shows tool, summary, countdown and both answers',(tester)async{
    await pump(tester,session('waiting_approval',pending:1),approvals:[approval()],away:const AwayState(on:true));
    expect(find.text('Needs your approval'),findsOneWidget);
    expect(find.text('Bash'),findsOneWidget);
    expect(find.text('npm test -- --watch=false'),findsOneWidget);
    expect(find.textContaining(RegExp(r'^[34]:\d\d$')),findsOneWidget);
    expect(find.text('Allow'),findsOneWidget);
    expect(find.text('Deny'),findsOneWidget);
    expectNoAgentControls();
  });

  testWidgets('Deny sends immediately and waits for the PC',(tester)async{
    final api=FakeApi();
    await pump(tester,session('waiting_approval'),approvals:[approval()],api:api);
    await tester.tap(find.text('Deny'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds:300));
    expect(api.calls,[('d1',approvalId,false)]);
    expect(find.textContaining('Denied · sent, waiting for my-pc'),findsOneWidget);
    expect(find.text('Allow'),findsNothing);
  });

  testWidgets('Allow asks for a light confirmation first',(tester)async{
    final api=FakeApi();
    await pump(tester,session('waiting_approval'),approvals:[approval()],api:api);
    await tester.tap(find.text('Allow'));
    await tester.pump(const Duration(milliseconds:300));
    expect(find.text('Allow Bash?'),findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(milliseconds:300));
    expect(api.calls,isEmpty);
    await tester.tap(find.text('Allow'));
    await tester.pump(const Duration(milliseconds:300));
    await tester.tap(find.widgetWithText(FilledButton,'Allow').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds:300));
    expect(api.calls,[('d1',approvalId,true)]);
    expect(find.textContaining('Allowed · sent, waiting for my-pc'),findsOneWidget);
  });

  testWidgets('a request that is gone stops offering answers',(tester)async{
    final api=FakeApi(fail:const ApprovalFailure('This request is no longer open. It expired or was answered on the PC.',gone:true));
    await pump(tester,session('waiting_approval'),approvals:[approval()],api:api);
    await tester.tap(find.text('Deny'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds:300));
    expect(find.text('Deny'),findsNothing);
    expect(find.text('This request is no longer open. It expired or was answered on the PC.'),findsWidgets);
  });

  testWidgets('an expired request falls back to the PC',(tester)async{
    await pump(tester,session('waiting_approval'),approvals:[approval(left:const Duration(seconds:-5))]);
    expect(find.text('Expired. my-pc asks on screen as usual.'),findsOneWidget);
    expect(find.text('Allow'),findsNothing);
  });
}
