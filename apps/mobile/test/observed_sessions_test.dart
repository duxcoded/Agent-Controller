import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/features/sessions/observed_sessions.dart';

ObservedSession sample(String key,String status,{String freshness='observed',String? provider='cursor'})=>ObservedSession(key:key,status:status,lastKnownStatus:status,freshness:freshness,lastObservedAt:DateTime.fromMillisecondsSinceEpoch(1000),source:'official_hook',pendingCount:status=='waiting_input'?1:0,provider:provider,host:'cursor');
void main(){
  test('observed sessions sort attention first and filter independently',(){
    final device=Device(id:'pc',name:'DEV-PC',online:true,platform:'win32',providers:const {},sessions:[
      sample('r','running'),sample('w','waiting_input'),sample('s','unknown',freshness:'stale'),sample('c','completed',provider:'codex'),
    ]);
    final rows=observedRows([device]);
    expect(rows.map((r)=>r.$2.key),['w','r','c','s']);
    expect(rows.where((r)=>matchesObserved(r,filter:SessionFilter.waiting)).single.$2.key,'w');
    expect(rows.where((r)=>matchesObserved(r,query:'dev-pc',provider:'codex')).single.$2.key,'c');
    expect(rows.where((r)=>matchesObserved(r,filter:SessionFilter.unknown)).single.$2.key,'s');
  });
}
