import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/activity.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/push.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/notifications/notifications.dart';

ActivityEntry e(int id,String? status,{String kind='session_observed',DateTime? at})=>ActivityEntry(
  id:id,deviceId:'d1',deviceName:'my-pc',kind:kind,receivedAt:at??DateTime.now(),sessionKey:kind=='session_observed'?'s$id':null,status:status,provider:'claude-code');

Future<void> pump(WidgetTester tester,{RelayConfig? config,List<ActivityEntry> events=const []}) async {
  tester.view.physicalSize=const Size(1080,5000);
  tester.view.devicePixelRatio=2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(overrides:[
    configProvider.overrideWith((ref)=>config),
    activityProvider.overrideWith((ref)async=>events),
    pushInfoProvider.overrideWith((ref)async=>const PushInfo(available:true)),
  ],child:const MaterialApp(home:NotificationsPage())));
  await tester.pump();
  await tester.pump(const Duration(milliseconds:600));
}

void main(){
  test('headlines and attention',(){
    expect(activityHeadline(e(1,'waiting_approval')),'Asking for permission');
    expect(activityHeadline(e(2,null,kind:'device_reconnected')),'PC came back online');
    expect(needsAttention(e(3,'failed')),isTrue);
    expect(needsAttention(e(4,'running')),isFalse);
    final now=DateTime(2026,11,25,10);
    expect(dayLabel(DateTime(2026,11,25,1),now:now),'Today');
    expect(dayLabel(DateTime(2026,11,24,23),now:now),'Yesterday');
    expect(dayLabel(DateTime(2026,11,20,9),now:now),'2026-11-20');
  });

  testWidgets('without a relay the feed says it is not connected',(tester)async{
    await pump(tester);
    expect(find.text('No activity feed connected'),findsOneWidget);
    expect(find.text('Push alerts'),findsOneWidget);
  });

  testWidgets('feed groups by day and filters to what needs you',(tester)async{
    final yesterday=DateTime.now().subtract(const Duration(days:1));
    await pump(tester,config:RelayConfig('https://sync.example.com','aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'),events:[
      e(3,'waiting_input'),e(2,'running'),e(1,'failed',at:yesterday),
    ]);
    expect(find.text('Today'),findsOneWidget);
    expect(find.text('Yesterday'),findsOneWidget);
    expect(find.text('Needs you · 2'),findsOneWidget);
    expect(find.text('Started working'),findsOneWidget);
    expect(find.text('Off'),findsOneWidget);
    await tester.tap(find.text('Needs you · 2'));
    await tester.pump(const Duration(milliseconds:600));
    expect(find.text('Started working'),findsNothing);
    expect(find.text('Waiting for your reply'),findsOneWidget);
    expect(find.text('Failed'),findsOneWidget);
  });
}
