import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/shared/nav_bar.dart';

ObservedSession obs(String key,String status,{String freshness='observed'})=>ObservedSession.fromJson({
  'sessionKey':key,'status':status,'lastKnownStatus':status,'freshness':freshness,
  'lastObservedAt':DateTime.now().millisecondsSinceEpoch,'source':'official_hook','pendingCount':1,'provider':'claude-code'});

Future<void> pump(WidgetTester tester,int waiting,{int index=0,ValueChanged<int>? onSelect}) async {
  await tester.pumpWidget(ProviderScope(overrides:[waitingCountProvider.overrideWithValue(waiting),runningCountProvider.overrideWithValue(0)],
    child:MaterialApp(home:Scaffold(body:Center(child:SyncNavBar(index:index,onSelect:onSelect??(_){},onCreate:(){}))))));
  await tester.pump(const Duration(milliseconds:300));
}

void main(){
  testWidgets('four tabs; only the open one shows its name; no badge when nothing waits',(tester)async{
    await pump(tester,0);
    expect(find.text('Home'),findsOneWidget);
    for(final l in ['Sessions','Projects','Usage']){expect(find.text(l),findsNothing);expect(find.bySemanticsLabel(l),findsOneWidget);}
    expect(find.text('Settings'),findsNothing);
    expect(find.bySemanticsLabel('New session'),findsOneWidget);
    expect(find.text('0'),findsNothing);
  });

  testWidgets('Home shows an orange count of agents waiting, capped at 9+',(tester)async{
    await pump(tester,2,index:1);
    expect(find.text('2'),findsOneWidget);
    expect(find.bySemanticsLabel('Home, 2 waiting on you'),findsOneWidget);
    await pump(tester,14,index:1);
    expect(find.text('9+'),findsOneWidget);
  });

  testWidgets('tapping a tab reports its index; + starts a session',(tester)async{
    int? picked;var created=false;
    await tester.pumpWidget(ProviderScope(overrides:[waitingCountProvider.overrideWithValue(0),runningCountProvider.overrideWithValue(0)],
      child:MaterialApp(home:Scaffold(body:Center(child:SyncNavBar(index:0,onSelect:(i)=>picked=i,onCreate:()=>created=true))))));
    await tester.tap(find.bySemanticsLabel('Usage'));
    expect(picked,3);
    await tester.tap(find.bySemanticsLabel('New session'));
    expect(created,isTrue);
  });


  testWidgets('rails: compact shows icons and settings; extended names every place and the counts',(tester)async{
    Future<void> rail(bool extended,double height)async{
      await tester.pumpWidget(ProviderScope(overrides:[waitingCountProvider.overrideWithValue(2),runningCountProvider.overrideWithValue(3)],
        child:MaterialApp(home:Scaffold(body:Align(alignment:Alignment.topLeft,child:SizedBox(height:height,
          child:SyncRail(index:1,onSelect:(_){},onCreate:(){},onSettings:(){},extended:extended,compact:height<420)))))));
      await tester.pump(const Duration(milliseconds:300));
    }
    await rail(false,360);
    expect(tester.takeException(),isNull);
    expect(find.text('Sessions'),findsOneWidget);
    expect(find.bySemanticsLabel('Home, 2 waiting on you'),findsOneWidget);
    expect(find.bySemanticsLabel('Settings'),findsOneWidget);
    await rail(true,760);
    expect(tester.takeException(),isNull);
    for(final l in ['Home','Sessions','Projects','Usage','Settings','New session']){expect(find.text(l),findsOneWidget);}
    expect(find.text('2 need you'),findsOneWidget);
  });

  test('waiting count uses approval and input states from fresh observations only',()async{
    final container=ProviderContainer(overrides:[
      configProvider.overrideWith((ref)=>const RelayConfig('https://relay.example','t')),
      devicesProvider.overrideWith((ref)async=>[Device(id:'d',name:'pc',online:true,platform:'win32',providers:const {},sessions:[
        obs('a','waiting_approval'),obs('b','waiting_input'),obs('c','waiting_input',freshness:'stale'),obs('d','running'),
      ])]),
    ]);
    addTearDown(container.dispose);
    await container.read(devicesProvider.future);
    expect(container.read(waitingCountProvider),2);
  });
}
