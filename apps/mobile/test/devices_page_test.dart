import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/devices/devices.dart';

ObservedSession s(String key,String status,{String freshness='observed'})=>ObservedSession.fromJson({
  'sessionKey':key,'status':status,'lastKnownStatus':status,'freshness':freshness,
  'lastObservedAt':DateTime.now().millisecondsSinceEpoch,'source':'official_hook','pendingCount':0,
  'provider':'claude-code','host':'terminal','project':'proj-$key',
});

Device pc({bool online=true,List<ObservedSession> sessions=const []})=>Device(id:'d1',name:'my-pc',online:online,platform:'win32',
  providers:const {'claude-code':true,'codex':false},sessions:sessions,collectorEnabled:true,lastSeen:DateTime.now());

Future<void> pump(WidgetTester tester,Widget home,Device device) async {
  tester.view.physicalSize=const Size(1080,5000);
  tester.view.devicePixelRatio=2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(overrides:[
    configProvider.overrideWith((ref)=>const RelayConfig('https://relay.example','t')),
    devicesProvider.overrideWith((ref)async=>[device]),
  ],child:MaterialApp(home:home)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds:600));
}

void main(){
  test('session summary counts only fresh observations',(){
    expect(sessionSummary(pc()),'');
    expect(sessionSummary(pc(sessions:[s('a','running'),s('b','running'),s('c','waiting_input'),s('d','idle'),s('e','running',freshness:'stale')])),
      '2 running · 1 waiting · 1 idle · 1 other');
  });

  testWidgets('device card shows OS, found tools and what agents are doing',(tester)async{
    await pump(tester,const DevicesPage(),pc(sessions:[s('a','running'),s('b','idle')]));
    expect(find.text('my-pc'),findsOneWidget);
    expect(find.text('Windows · Claude Code'),findsOneWidget);
    expect(find.text('1 running · 1 idle'),findsOneWidget);
    expect(find.text('PC online'),findsOneWidget);
  });

  testWidgets('detail lists agents and says found tools are only candidates',(tester)async{
    await pump(tester,const DeviceDetailPage(deviceId:'d1'),pc(sessions:[s('a','idle'),s('b','waiting_approval')]));
    expect(find.text('Agents · 2'),findsOneWidget);
    expect(find.text('proj-b'),findsOneWidget);
    expect(find.text('Found'),findsOneWidget);
    expect(find.text('Not found'),findsOneWidget);
    expect(find.textContaining('do not confirm sign-in'),findsOneWidget);
    // Waiting agent is listed first.
    expect(tester.getTopLeft(find.text('proj-b')).dy,lessThan(tester.getTopLeft(find.text('proj-a')).dy));
  });

  testWidgets('offline PC explains why no sessions are reported',(tester)async{
    await pump(tester,const DeviceDetailPage(deviceId:'d1'),pc(online:false));
    expect(find.text('Offline'),findsOneWidget);
    expect(find.textContaining('This PC is offline'),findsOneWidget);
    expect(find.text('Unavailable while offline'),findsOneWidget);
  });
}
