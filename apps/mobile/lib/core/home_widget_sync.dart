import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:home_widget/home_widget.dart';
import 'connection.dart';
import 'models.dart';
import 'state.dart';

/// Home-screen widgets (Android app widget, iOS WidgetKit) cannot reach the
/// relay themselves: the relay token stays in secure storage and PC
/// heartbeats may be sealed. The app writes a small snapshot of what it last
/// saw, and the widget says how old that snapshot is.
///
/// Only what the widget shows is written: project folder name, agent,
/// status, tool name and usage percentages. Never prompts, replies, paths
/// or the relay address.
const widgetAppGroup='group.vn.inviv.pyggsync';
const widgetSnapshotKey='pygg_widget_snapshot';
const androidWidgetName='vn.inviv.pyggsync.widget.PyggWidgetProvider';
/// WidgetKit kinds (ios/PyggWidget/PyggWidget.swift): two widgets the user
/// can stack, since iOS widgets cannot page themselves.
const iosTasksKind='PyggTasksWidget';
const iosUsageKind='PyggUsageWidget';

/// Statuses the Tasks page lists, most urgent first.
const _taskOrder={'waiting_approval':0,'waiting_input':0,'running':1,'starting':1,'rate_limited':2,'failed':3,'interrupted':3};

@visibleForTesting
Map<String,Object?> widgetSnapshot({required bool paired,required List<Device>? devices,required bool relayError,DateTime? now}){
  final at=(now??DateTime.now()).millisecondsSinceEpoch;
  if(!paired)return {'v':1,'state':'not_paired','at':at};
  if(devices==null)return {'v':1,'state':relayError?'error':'loading','at':at};
  final tasks=<Map<String,Object?>>[];
  final seen=<String>{};
  for(final d in devices){
    // Phone-started sessions carry their folder name in the workspace list.
    for(final m in d.managed){
      if(!_taskOrder.containsKey(m.status))continue;
      if(m.sessionKey!=null)seen.add('${d.id}/${m.sessionKey}');
      tasks.add({'title':d.workspace(m.workspaceId)?.name??'Phone task','agent':m.agent,'agentLabel':providerDisplayName(m.agent),
        'status':m.status=='starting'?'running':m.status,'activity':m.activity==null?null:toolName(m.activity!),'pc':d.name,'since':m.updatedAt.millisecondsSinceEpoch});
    }
  }
  for(final d in devices){
    if(d.withheld)continue;
    for(final s in d.sessions){
      if(!s.observed||!_taskOrder.containsKey(s.status)||seen.contains('${d.id}/${s.key}'))continue;
      tasks.add({'title':s.title,'agent':s.provider??'unknown','agentLabel':s.providerLabel,
        'status':s.status,'activity':s.status=='running'&&s.activity!=null?toolName(s.activity!):null,'pc':d.name,'since':s.lastObservedAt.millisecondsSinceEpoch});
    }
  }
  tasks.sort((a,b){
    final r=_taskOrder[a['status']]!.compareTo(_taskOrder[b['status']]!);
    return r!=0?r:(b['since'] as int).compareTo(a['since'] as int);
  });
  // Claude Code and Codex first, as on the Usage page; one row per account
  // provider (the freshest reading across PCs, since PCs share the account).
  final best=<String,(Device,ProviderQuota)>{};
  for(final d in devices){
    for(final q in d.quotas){
      final prev=best[q.provider];
      if(prev==null||q.observedAt.isAfter(prev.$2.observedAt))best[q.provider]=(d,q);
    }
  }
  final order=[...const ['claude-code','codex'].where(best.containsKey),...best.keys.where((k)=>k!='claude-code'&&k!='codex')];
  final usage=[for(final p in order.take(4)) {
    'agent':p,'label':best[p]!.$2.label,'observedAt':best[p]!.$2.observedAt.millisecondsSinceEpoch,
    'windows':[for(final w in best[p]!.$2.windows.take(2)) {'label':_short(w),'used':w.usedPercent,'resetsAt':w.resetsAt?.millisecondsSinceEpoch}],
  }];
  return {
    'v':1,'state':'ok','at':at,
    'pcs':devices.length,'online':devices.where((d)=>d.online).length,
    'running':tasks.where((t)=>t['status']=='running').length,
    'waiting':tasks.where((t)=>_taskOrder[t['status']]==0).length,
    'total':tasks.length,
    'locked':devices.where((d)=>d.withheld).length,
    'tasks':tasks.take(6).toList(),
    'usage':usage,
  };
}

/// Compact window names for the widget: `5h`, `7d`, `Weekly`.
String _short(QuotaWindow w){
  switch(w.slot){case 'daily':return 'Day';case 'weekly':return 'Week';case 'monthly':return 'Month';case 'credits':return 'Credits';}
  final m=w.windowMinutes??(w.slot=='five_hour'?300:w.slot=='seven_day'?10080:null);
  if(m==null)return w.slot=='primary'?'Short':'Long';
  if(m%1440==0)return '${m~/1440}d';
  if(m%60==0)return '${m~/60}h';
  return '${m}m';
}

/// Keeps the widgets in step with what the app sees. Writes only when the
/// snapshot changes (ignoring its timestamp), at most every few seconds.
class HomeWidgetSync {
  HomeWidgetSync(this.ref);
  final Ref ref;
  String? _last;
  DateTime _lastAt=DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _pending;
  static bool get supported=>!kIsWeb&&(defaultTargetPlatform==TargetPlatform.android||defaultTargetPlatform==TargetPlatform.iOS);

  void start(){
    if(!supported)return;
    if(defaultTargetPlatform==TargetPlatform.iOS){unawaited(HomeWidget.setAppGroupId(widgetAppGroup).catchError((Object _)=>null));}
    if(defaultTargetPlatform==TargetPlatform.android){unawaited(HomeWidget.registerInteractivityCallback(widgetBackground).catchError((Object _)=>null));}
    ref.listen(configProvider,(_,__)=>_schedule(),fireImmediately:true);
    ref.listen(devicesProvider,(_,__)=>_schedule());
  }

  void _schedule(){
    _pending?.cancel();
    _pending=Timer(const Duration(milliseconds:400),()=>unawaited(_write()));
  }

  Future<void> _write()async{
    final result=ref.read(devicesProvider);
    final snap=widgetSnapshot(paired:ref.read(configProvider)!=null,devices:result.valueOrNull,relayError:result.hasError);
    final key=jsonEncode({...snap,'at':0});
    // A failed refresh keeps the last good snapshot: the widget shows its age.
    if(snap['state']=='loading'||(snap['state']=='error'&&_last!=null))return;
    // Unchanged content is still rewritten once a minute so the age stays true.
    final now=DateTime.now();
    if(key==_last&&now.difference(_lastAt)<const Duration(minutes:1))return;
    _last=key;_lastAt=now;
    await saveWidgetSnapshot(snap);
  }

  void dispose()=>_pending?.cancel();
}

final homeWidgetSyncProvider=Provider<HomeWidgetSync>((ref){
  final sync=HomeWidgetSync(ref)..start();
  ref.onDispose(sync.dispose);
  return sync;
});

/// Writes [snap] where the widgets read it and asks them to redraw.
Future<void> saveWidgetSnapshot(Map<String,Object?> snap)async{
  try{
    await HomeWidget.saveWidgetData<String>(widgetSnapshotKey,jsonEncode(snap));
    await HomeWidget.updateWidget(qualifiedAndroidName:androidWidgetName,iOSName:iosTasksKind);
    if(defaultTargetPlatform==TargetPlatform.iOS)await HomeWidget.updateWidget(iOSName:iosUsageKind);
  }catch(_){/* A widget is a convenience: never let it break the app. */}
}

/// The widget's Refresh button (Android), run by home_widget in a background
/// isolate while the app may be closed: load the saved connection, fetch the
/// PCs once exactly as the app does, and save a new snapshot. A failure
/// leaves the last snapshot, whose age the widget shows.
@pragma('vm:entry-point')
Future<void> widgetBackground(Uri? uri)async{
  if(uri?.host!='widget'||uri?.path!='/refresh')return;
  final config=await const ConnectionVault().restore().timeout(const Duration(seconds:10),onTimeout:()=>null).catchError((Object _)=>null);
  if(config==null){await saveWidgetSnapshot(widgetSnapshot(paired:false,devices:null,relayError:false));return;}
  final container=ProviderContainer(overrides:[configProvider.overrideWith((_)=>config)]);
  try{
    final devices=await container.read(devicesProvider.future);
    await saveWidgetSnapshot(widgetSnapshot(paired:true,devices:devices,relayError:false));
  }catch(_){
    // Re-save the last snapshot unchanged so at least the age label updates.
    try{await HomeWidget.updateWidget(qualifiedAndroidName:androidWidgetName);}catch(_){}
  }finally{container.dispose();}
}

/// App routes a widget tap may open; anything else opens Home.
String widgetRoute(Uri? uri){
  if(uri==null||uri.scheme!='pyggsync'||uri.host!='widget')return '/';
  return const {'/','/sessions','/usage','/settings'}.contains(uri.path)?uri.path:'/';
}

/// "Add widget to Home screen": asks the launcher to place the widget
/// (Android 8+, launchers that support pinning; the launcher confirms).
/// Shows nothing where pinning is not possible, iOS included.
class AddWidgetTile extends StatelessWidget {
  const AddWidgetTile({super.key,this.divider=false});
  final bool divider;
  static Future<bool> _supported()async{
    if(!HomeWidgetSync.supported||defaultTargetPlatform!=TargetPlatform.android)return false;
    try{return await HomeWidget.isRequestPinWidgetSupported()??false;}catch(_){return false;}
  }
  @override
  Widget build(BuildContext context)=>FutureBuilder<bool>(future:_supported(),builder:(context,snap){
    if(snap.data!=true)return const SizedBox.shrink();
    return Column(children:[
      if(divider) const Divider(height:1),
      ListTile(contentPadding:EdgeInsets.zero,leading:const Icon(Icons.widgets_outlined),title:const Text('Add widget to Home screen'),
        subtitle:const Text('Running tasks and usage at a glance'),
        onTap:()async{try{await HomeWidget.requestPinWidget(qualifiedAndroidName:androidWidgetName);}catch(_){}}),
    ]);
  });
}
