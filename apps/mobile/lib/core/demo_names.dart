import 'package:flutter/foundation.dart';

/// Screenshot mode for marketing images: swaps PC names, folder names,
/// branches and agent replies for neutral ones as data is parsed, so real
/// screens can be shown without exposing private names or messages.
///
/// Only a debug build started with `--dart-define=PYGG_DEMO_NAMES=true`
/// turns it on; release and profile builds always show real data.
const _requested=bool.fromEnvironment('PYGG_DEMO_NAMES');
bool get demoNames=>kDebugMode&&_requested;

const _pcs=['Workstation','Laptop','Studio PC'];
const _projects=['web-app','api','mobile-app','docs','design-system','cli','billing','search','infra','analytics','checkout','admin',
  'auth','payments','landing','dashboard','worker','sdk','notifications','editor','reports','gateway','storefront','onboarding','scheduler','inbox','media','ledger','tracker','console'];
const _replies=[
  'Tests pass. I also added a case for an empty cart.',
  'Refactored the auth middleware and updated the docs.',
  'The build is green. Want me to open a pull request?',
  'Found the slow query; an index fixes it.',
  'Migrated the settings screen to the new components.',
];

int _hash(String s)=>s.codeUnits.fold(7,(h,c)=>(h*31+c)&0x7fffffff);
final _seen=<String,String>{};
String _pick(String kind,String real,List<String> pool){
  final key='$kind:$real';
  return _seen.putIfAbsent(key,(){
    final used=_seen.entries.where((e)=>e.key.startsWith('$kind:')).map((e)=>e.value).toSet();
    final start=_hash(real)%pool.length;
    for(var i=0;i<pool.length;i++){final v=pool[(start+i)%pool.length];if(!used.contains(v))return v;}
    return '${pool[start]}-${used.length}';
  });
}

String demoPc(String real)=>demoNames?_pick('pc',real,_pcs):real;
String demoProject(String real)=>demoNames?_pick('project',real,_projects):real;
String? demoBranch(String? real)=>!demoNames||real==null||real=='main'||real=='master'?real:'feature/${_pick('project',real,_projects)}';
String? demoReply(String? real)=>!demoNames||real==null?real:_replies[_hash(real)%_replies.length];
