import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/home_widget_sync.dart';
import 'package:pygg_sync/core/models.dart';

Map<String,dynamic> _pc({String id='pc1',String name='Studio',bool online=true,List<Map<String,dynamic>> sessions=const [],List<Map<String,dynamic>> quotas=const [],String? privacy})=>{
  'deviceId':id,'name':name,'online':online,'platform':'win32','providers':[],
  'sessions':sessions,'quotas':quotas,if(privacy!=null)'privacy':privacy,
};
Map<String,dynamic> _session(String key,String status,{String project='api',String? activity,int at=1000})=>{
  'sessionKey':key,'status':status,'lastKnownStatus':status,'freshness':'observed','lastObservedAt':at,
  'source':'hook','pendingCount':0,'provider':'claude-code','project':project,if(activity!=null)'activity':activity,
};

void main(){
  test('not paired says so and carries nothing else',(){
    final s=widgetSnapshot(paired:false,devices:null,relayError:false);
    expect(s['state'],'not_paired');
    expect(s.containsKey('tasks'),isFalse);
  });

  test('waiting sessions come before running ones; idle is left out',(){
    final devices=[Device.fromJson(_pc(sessions:[
      _session('a','running',project:'web',activity:'Edit',at:3000),
      _session('b','waiting_approval',project:'api',at:1000),
      _session('c','idle',project:'docs'),
    ]))];
    final s=widgetSnapshot(paired:true,devices:devices,relayError:false);
    final tasks=s['tasks'] as List;
    expect(tasks.map((t)=>t['title']),['api','web']);
    expect(s['running'],1);
    expect(s['waiting'],1);
    expect(tasks.last['activity'],'Edit');
  });

  test('withheld PCs are counted, not listed',(){
    final devices=[Device.fromJson(_pc(privacy:'not_trusted',sessions:[_session('a','running')]))];
    final s=widgetSnapshot(paired:true,devices:devices,relayError:false);
    expect(s['tasks'],isEmpty);
    expect(s['locked'],1);
  });

  test('usage keeps the freshest reading per provider, Claude Code first',(){
    Map<String,dynamic> q(String p,int at,int used)=>{'provider':p,'observedAt':at,'windows':[{'slot':'five_hour','usedPercent':used,'windowMinutes':300}]};
    final devices=[
      Device.fromJson(_pc(id:'a',quotas:[q('codex',1000,10),q('claude-code',1000,50)])),
      Device.fromJson(_pc(id:'b',quotas:[q('codex',5000,82)])),
    ];
    final usage=widgetSnapshot(paired:true,devices:devices,relayError:false)['usage'] as List;
    expect(usage.map((u)=>u['agent']),['claude-code','codex']);
    expect((usage[1]['windows'] as List).single,{'label':'5h','used':82,'resetsAt':null});
  });

  test('widget taps open only known routes',(){
    expect(widgetRoute(Uri.parse('pyggsync://widget/usage')),'/usage');
    expect(widgetRoute(Uri.parse('pyggsync://widget/sessions')),'/sessions');
    expect(widgetRoute(Uri.parse('pyggsync://widget/devices/pc1')),'/');
    expect(widgetRoute(Uri.parse('https://evil.example/usage')),'/');
  });
}
