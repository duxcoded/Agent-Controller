import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/usage/usage.dart';

const deviceId='0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
Device pc({List<ProviderQuota> quotas=const []})=>Device(id:deviceId,name:'my-pc',online:true,platform:'win32',providers:const {},quotas:quotas);
ProviderQuota quota(String provider,List<QuotaWindow> windows)=>ProviderQuota(provider:provider,observedAt:DateTime.now(),ordinaryUsageAllowed:true,windows:windows);

Future<void> pump(WidgetTester tester,List<Device> devices) async {
  tester.view.physicalSize=const Size(1080,5000);
  tester.view.devicePixelRatio=2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(overrides:[
    configProvider.overrideWith((ref)=>const RelayConfig('https://relay.example','t')),
    devicesProvider.overrideWith((ref)async=>devices),
  ],child:const MaterialApp(home:Scaffold(body:UsagePage()))));
  await tester.pump();
  await tester.pump(const Duration(seconds:1));
}

void main(){
  test('reset countdown',(){
    final now=DateTime(2026,11,25,12);
    expect(untilText(now.add(const Duration(minutes:42)),now:now),'in 42 min');
    expect(untilText(now.add(const Duration(hours:1,minutes:42)),now:now),'in 1 h 42 min');
    expect(untilText(now.add(const Duration(days:3)),now:now),'in 3 days');
    expect(untilText(now.subtract(const Duration(minutes:1)),now:now),'reset time has passed');
  });

  test('quotas parse per provider; old Codex quota is a fresh-only fallback',(){
    final now=DateTime.now().millisecondsSinceEpoch;
    Map<String,Object?> base(Map<String,Object?> extra)=>{'deviceId':deviceId,'name':'pc','online':true,'platform':'win32','providers':const [],...extra};
    final d=Device.fromJson(base({'quotas':[
      {'provider':'claude-code','observedAt':now,'ordinaryUsageAllowed':null,'windows':[{'slot':'five_hour','usedPercent':34,'windowMinutes':null,'resetsAt':now+3600000},{'slot':'seven_day','usedPercent':12,'windowMinutes':null,'resetsAt':null}]},
      {'provider':'codex','observedAt':now,'ordinaryUsageAllowed':true,'windows':[{'slot':'primary','usedPercent':5,'windowMinutes':300,'resetsAt':(now~/1000)+600}]},
      {'provider':'gemini','observedAt':now,'windows':[]},
    ]}));
    expect(d.quotas.map((q)=>q.provider),['claude-code','codex']);
    expect(d.quotaFor('claude-code')!.windows.first.label,'5-hour window');
    expect(d.quotaFor('claude-code')!.windows.last.label,'7-day window');
    // resetsAt in ms and in seconds land on the same scale.
    expect(d.quotaFor('claude-code')!.windows.first.resetsAt!.isAfter(DateTime.now()),isTrue);
    expect(d.quotaFor('codex')!.windows.first.resetsAt!.difference(DateTime.now()).inMinutes,inInclusiveRange(8,10));
    final legacy=Device.fromJson(base({'quota':{'observedAt':now,'ordinaryUsageAllowed':true,'windows':[{'slot':'primary','usedPercent':5,'windowMinutes':300,'resetsAt':null}]}}));
    expect(legacy.quotas.single.provider,'codex');
    final stale=Device.fromJson(base({'quota':{'observedAt':now-3600000,'ordinaryUsageAllowed':true,'windows':const []}}));
    expect(stale.quotas,isEmpty);
    final broken=Device.fromJson(base({'quota':{'observedAt':'x'},'quotas':'nope'}));
    expect(broken.quotas,isEmpty);
  });

  testWidgets('nothing reported says so per provider, without invented numbers',(tester)async{
    await pump(tester,[pc()]);
    expect(find.text('No usage reported yet'),findsOneWidget);
    expect(find.text('Not reported yet'),findsNWidgets(2));
    expect(find.text('Claude Code'),findsOneWidget);
    expect(find.text('Codex'),findsOneWidget);
    expect(find.textContaining('%'),findsNothing);
  });

  testWidgets('Claude Code and Codex cards show windows, what is left and the reset',(tester)async{
    final reset=DateTime.now().add(const Duration(hours:2,minutes:5));
    await pump(tester,[pc(quotas:[
      quota('claude-code',[QuotaWindow('five_hour',92,null,reset),QuotaWindow('seven_day',12,null,null)]),
      quota('codex',[QuotaWindow('primary',30,300,null)]),
    ])]);
    expect(find.text('Account limits'),findsOneWidget);
    expect(find.text('5-hour window'),findsNWidgets(2));
    expect(find.text('7-day window'),findsOneWidget);
    expect(find.text('92'),findsOneWidget);
    expect(find.textContaining('8% left'),findsOneWidget);
    expect(find.text('Codex'),findsOneWidget);
    expect(find.text('Not reported yet'),findsNothing);
    expect(find.textContaining('Sample'),findsNothing);
  });

  testWidgets('a window over 100% says it is over the limit',(tester)async{
    await pump(tester,[pc(quotas:[quota('claude-code',[QuotaWindow('five_hour',104,null,null)])])]);
    expect(find.text('104'),findsOneWidget);
    expect(find.textContaining('Over the limit'),findsOneWidget);
  });

  test('every agent the PC reports is kept, with the new calendar slots',(){
    final now=DateTime.now().millisecondsSinceEpoch;
    Map<String,dynamic> r(String p,List<Map<String,Object?>> w)=>{'provider':p,'observedAt':now,'ordinaryUsageAllowed':null,'windows':w};
    final d=Device.fromJson({'deviceId':deviceId,'name':'pc','online':true,'platform':'win32','providers':const [],'quotas':[
      r('claude-code',[{'slot':'five_hour','usedPercent':10,'windowMinutes':null,'resetsAt':null}]),
      r('kiro',[{'slot':'credits','usedPercent':40,'windowMinutes':null,'resetsAt':1800000000}]),
      r('cursor',[{'slot':'monthly','usedPercent':7,'windowMinutes':43200,'resetsAt':null}]),
      r('qoder',[{'slot':'daily','usedPercent':1,'windowMinutes':1440,'resetsAt':null},{'slot':'weekly','usedPercent':2,'windowMinutes':null,'resetsAt':null}]),
      r('not-an-agent',[{'slot':'primary','usedPercent':1,'windowMinutes':null,'resetsAt':null}]),
    ]});
    expect(d.quotas.map((q)=>q.provider),['claude-code','kiro','cursor','qoder']);
    expect(d.quotaFor('kiro')!.label,'Kiro');
    expect(d.quotaFor('kiro')!.windows.single.label,'Credits');
    expect(d.quotaFor('cursor')!.windows.single.label,'Monthly window');
    expect(d.quotaFor('qoder')!.windows.map((w)=>w.label),['Daily window','Weekly window']);
  });

  testWidgets('cards for every reporting agent; only Claude and Codex get a not-reported hint; old readings say their age',(tester)async{
    await pump(tester,[pc(quotas:[
      quota('kiro',[QuotaWindow('credits',40,null,null)]),
      ProviderQuota(provider:'cursor',observedAt:DateTime.now().subtract(const Duration(hours:2)),ordinaryUsageAllowed:null,windows:[QuotaWindow('monthly',7,null,null)]),
    ])]);
    expect(find.text('Kiro'),findsOneWidget);
    expect(find.text('Credits'),findsOneWidget);
    expect(find.text('Cursor'),findsOneWidget);
    expect(find.text('Monthly window'),findsOneWidget);
    expect(find.text('Updated 2 h ago'),findsOneWidget);
    expect(find.text('Not reported yet'),findsNWidgets(2));
    expect(tester.getTopLeft(find.text('Claude Code')).dy,lessThan(tester.getTopLeft(find.text('Kiro')).dy));
  });
}
