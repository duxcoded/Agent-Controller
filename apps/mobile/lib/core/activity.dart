import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'models.dart';
import 'state.dart';
import 'demo_names.dart';

class ActivityEntry {
  const ActivityEntry({required this.id,required this.deviceId,required this.deviceName,required this.kind,required this.receivedAt,this.sessionKey,this.status,this.provider,this.observedAt,this.active,this.lastSeen,this.behavior,this.tool,this.on,this.type,this.ok,this.error,this.check});
  final int id;
  final String deviceId,deviceName,kind;
  final DateTime receivedAt;
  final String? sessionKey,status,provider;
  final DateTime? observedAt;
  /// device_offline: running or waiting sessions when the PC dropped off.
  final int? active;
  /// device_offline: the PC's last heartbeat.
  final DateTime? lastSeen;
  /// approval_decided: allow/deny and the tool; away_changed: on;
  /// command_sent / command_finished: type, ok, error.
  final String? behavior,tool,type,error;
  final bool? on,ok;
  /// check_finished: "test" or "build".
  final String? check;
  /// Older and newer relays add kinds and fields over time. Only id, deviceId,
  /// kind and receivedAt are required; a missing PC name is filled in from the
  /// device list by the UI. Anything else wrong drops just this entry.
  static ActivityEntry? tryParse(Object? raw){
    if(raw is! Map)return null;
    final id=raw['id'],deviceId=raw['deviceId'],kind=raw['kind'],received=raw['receivedAt'];
    if(id is! int||deviceId is! String||kind is! String||received is! int)return null;
    String? str(String k)=>raw[k] is String?raw[k] as String:null;
    DateTime? ms(String k)=>raw[k] is int?DateTime.fromMillisecondsSinceEpoch(raw[k] as int).toLocal():null;
    return ActivityEntry(
      id:id,deviceId:deviceId,deviceName:str('deviceName')==null?'':demoPc(str('deviceName')!),kind:kind,
      receivedAt:DateTime.fromMillisecondsSinceEpoch(received).toLocal(),
      sessionKey:str('sessionKey'),status:str('status'),provider:str('provider'),observedAt:ms('observedAt'),
      active:raw['active'] is int&&(raw['active'] as int)>=0?raw['active'] as int:null,
      lastSeen:ms('lastSeen'),behavior:str('behavior'),tool:str('tool'),type:str('type'),error:str('error'),
      on:raw['on'] is bool?raw['on'] as bool:null,ok:raw['ok'] is bool?raw['ok'] as bool:null,
      check:const {'test','build'}.contains(raw['checkKind'])?raw['checkKind'] as String:const {'test','build'}.contains(raw['check'])?raw['check'] as String:null,
    );
  }
  factory ActivityEntry.fromJson(Map<String,dynamic> v)=>tryParse(v)??(throw const FormatException('Invalid activity entry'));
  ActivityEntry withDeviceName(String name)=>ActivityEntry(id:id,deviceId:deviceId,deviceName:name,kind:kind,receivedAt:receivedAt,sessionKey:sessionKey,status:status,
    provider:provider,observedAt:observedAt,active:active,lastSeen:lastSeen,behavior:behavior,tool:tool,on:on,type:type,ok:ok,error:error,check:check);
  String get title=>switch(kind){
    'device_first_seen'=>'Device first reported',
    'device_reconnected'=>'Device reported again',
    'device_offline'=>'PC went offline',
    'session_observed'=>'Session: ${status?.replaceAll('_',' ')??'unknown'}',
    'approval_decided'=>'${behavior=='allow'?'Allowed':'Denied'}${tool==null?'':' $tool'} from phone',
    'away_changed'=>'Away turned ${on==true?'on':'off'}',
    'session_continued'=>'Session continued from phone',
    'check_finished'=>'${check=='build'?'Build':'Tests'} ${ok==false?'failed':'passed'}${tool==null?'':' ($tool)'}',
    'command_sent'=>'${_commandLabel(type)} sent from phone',
    'command_finished'=>ok==false?'${_commandLabel(type)} failed${error==null?'':': $error'}':switch(type){'continue'=>'Continued on PC','decide'=>'Approval answer applied on PC','away'=>'Away switched on PC',_=>'${_commandLabel(type)} run on PC'},
    _=>'Activity reported',
  };
}
String _commandLabel(String? type)=>const {'start':'Task','prompt':'Follow-up','stop':'Stop','decide':'Approval answer','away':'Away switch',
  'continue':'Continue','enqueue':'Queued task','cancel':'Queue cancel','move':'Queue reorder','pause':'Queue pause','resume':'Queue resume'}[type]??'Command';

final activityProvider=FutureProvider.autoDispose<List<ActivityEntry>>((ref)async{
  final config=ref.watch(configProvider);
  if(config==null||!validRemoteConfig(config.url,config.token))return [];
  final client=http.Client();ref.onDispose(client.close);
  final req=http.Request('GET',Uri.parse(config.url).replace(path:'/v1/activity'))
    ..followRedirects=false
    ..headers['Authorization']='Bearer ${config.token}';
  return await (()async{
    final response=await client.send(req);
    if(response.statusCode==401)throw RelayUnauthorized(config);
    if(response.statusCode!=200)throw StateError('Activity unavailable');
    final bytes=BytesBuilder(copy:false);
    await for(final chunk in response.stream){
      if(bytes.length+chunk.length>512*1024)throw StateError('Activity response too large');
      bytes.add(chunk);
    }
    final data=jsonDecode(utf8.decode(bytes.takeBytes()));
    if(data is! Map<String,dynamic>||data['mode']!='self-hosted'||data['events'] is! List||(data['events'] as List).length>100)throw StateError('Unexpected activity response');
    var devices=ref.read(devicesProvider).valueOrNull;
    if(devices==null){try{devices=await ref.read(devicesProvider.future).timeout(const Duration(seconds:8));}catch(_){}}
    final names={for(final d in devices??const <Device>[]) if(!d.withheld) d.id:d.name};
    // The PC's own name (from its verified box for signed PCs) wins over what
    // the relay knows, which for those PCs is only "PC" or nothing.
    ActivityEntry named(ActivityEntry e){
      final n=names[e.deviceId];
      if(n!=null&&n.isNotEmpty)return e.withDeviceName(n);
      return e.deviceName.isEmpty?e.withDeviceName('PC'):e;
    }
    // Chat and diff fetches are internal commands, not something the user did.
    bool internal(ActivityEntry e)=>(e.kind=='command_sent'||e.kind=='command_finished')&&(e.type=='transcript'||e.type=='diff');
    return [for(final v in data['events'] as List) if(ActivityEntry.tryParse(v) case final e?) if(!internal(e)) named(e)];
  })().timeout(const Duration(seconds:8),onTimeout:(){client.close();throw StateError('Activity timeout');});
});
