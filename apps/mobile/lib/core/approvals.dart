import 'relay_clock.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'models.dart';
import 'demo_names.dart';
import 'e2ee/command_signer.dart';
import 'e2ee/signed.dart' show approvalDigest;
import 'e2ee/envelope.dart';
import 'state.dart';

/// The relay's pairing mailbox does not know the PC for this phone's login:
/// another relay, another account on the same relay, or an old relay.
class PcNotOnRelay extends ApprovalFailure {
  const PcNotOnRelay():super('This PC is not on your relay, or the relay does not support secure pairing yet.');
}

class ApprovalFailure implements Exception {
  const ApprovalFailure(this.message,{this.gone=false});
  final String message;
  /// The request no longer exists on the relay (expired, answered on the PC,
  /// or already decided), so the card should stop offering buttons.
  final bool gone;
  @override
  String toString()=>message;
}

/// Viewer-side calls for remote approvals and Away mode. Same transport rules
/// as the rest of the app: bearer token, no redirects, small bounded bodies,
/// eight-second timeout.
class ApprovalApi {
  const ApprovalApi({this.signer,this.offline});
  /// True when this phone's last list shows [deviceId] offline: the relay
  /// then answers remote_control_off, which would read as a setting.
  final bool Function(String deviceId)? offline;
  /// Signs and seals commands for PCs this phone paired with face to face
  /// (docs/51 §4). Null keeps every request in today's plaintext form.
  final CommandSigner? signer;

  /// The signed envelope for a paired PC, or null to send plaintext.
  Future<Map<String,Object>?> _signed(String deviceId,String commandId,String type,Map<String,Object?> fields)async{
    final s=signer;
    if(s==null)return null;
    try{return await s.envelope(deviceId:deviceId,commandId:commandId,type:type,fields:fields);}
    on PresenceNotConfirmed{throw const ApprovalFailure('Not sent: confirm it\'s you with your fingerprint, face or screen lock.');}
    on PcNoLongerTrusts{throw const ApprovalFailure('Not sent: this PC no longer trusts this phone. Pair face to face again: in Pygg Sync on the PC, open Phone and click Add a phone.');}
  }

  /// POST /v1/commands with a signed envelope; returns the command id.
  Future<String> _sendSigned(RelayConfig config,Map<String,Object> envelope,http.Client? client)async{
    final (status,res)=await _send(config,'POST','/v1/commands',envelope,client);
    if(status==202)return envelope['commandId'] as String;
    throw ApprovalFailure(_error(envelope['deviceId'],status,res));
  }

  String _error(Object? deviceId,int status,Map<String,dynamic> res)=>
    res['error']=='remote_control_off'&&deviceId is String&&(offline?.call(deviceId)??false)
      ?'This PC is offline. It gets nothing from this phone until Pygg Sync runs on it again.'
      :commandError(status,res);

  static String commandError(int status,Map<String,dynamic> res)=>switch(res['error']){
    'e2ee_required'=>'This PC only accepts commands from a phone paired face to face. Open the PC page and choose Pair face to face.',
    'remote_control_off'=>'Remote control is off on this PC. Turn it on in Pygg Sync on the PC.',
    'conversations_off'=>'Conversation sharing is off in Pygg Sync on the PC.',
    'unknown_target'=>'That folder, session or task is no longer available on the PC.',
    'not_allowed'=>'This PC cannot run that agent. Check that it is installed on the PC and allowed in Pygg Sync.',
    'wrong_viewer'=>'This was requested by another phone.',
    'duplicate'=>'This command was already sent.',
    'queue_full'=>'The PC has too many commands waiting. Try again in a minute.',
    _ when status==400=>'The relay rejected this command.',
    _ when status==401||status==403=>'This phone is not allowed to control this PC. Pair it again.',
    _=>'Could not send the command. Check the connection and try again.',
  };

  /// `answers` (AskUserQuestion only, with allow): exact question text → label,
  /// or labels joined with ", " for multi-select.
  /// For a paired PC the decision is a signed `decide` command carrying the
  /// digest of [approval] exactly as it was shown.
  Future<void> decide(RelayConfig config,{required String deviceId,required String approvalId,required bool allow,Map<String,String>? answers,Approval? approval,String? remember,http.Client? client})async{
    // "Always allow": only with allow, and only a scope the PC offered.
    if(remember!=null&&(!allow||!(approval?.remember.any((o)=>o.scope==remember)??false)))throw const ApprovalFailure('That option is not available for this request.');
    if(signer!=null&&await signer!.signs(deviceId)){
      if(approval==null||approval.approvalId!=approvalId)throw const ApprovalFailure('Open this request again to answer it.');
      final fields=<String,Object?>{'approvalId':approvalId,'behavior':allow?'allow':'deny',if(allow&&answers!=null)'answers':answers,if(remember!=null)'remember':remember,'approvalDigest':await approvalDigest(approval)};
      final env=await _signed(deviceId,newCommandId(),'decide',fields);
      if(env!=null){await _sendSigned(config,env,client);return;}
    }
    final (status,body)=await _send(config,'POST','/v1/approvals/decide',{'deviceId':deviceId,'approvalId':approvalId,'behavior':allow?'allow':'deny',if(allow&&answers!=null)'answers':answers,if(remember!=null)'remember':remember},client);
    if(status==200&&body['ok']==true)return;
    if(status==400&&body['error']=='invalid_answers')throw const ApprovalFailure('The relay did not accept these answers. Answer on the PC instead.');
    if(status==404)throw const ApprovalFailure('This request is no longer open. It expired or was answered on the PC.',gone:true);
    if(status==409)throw const ApprovalFailure('This request was already answered.',gone:true);
    if(status==401||status==403)throw const ApprovalFailure('This phone is not allowed to answer requests. Pair it again.');
    throw const ApprovalFailure('Could not send your answer. Check the connection and try again.');
  }

  /// For a paired PC, Away is a signed `away` command; the PC applies it on
  /// its next check and reports the value in its heartbeat, so the returned
  /// state is the request, not yet the PC's.
  Future<AwayState> setAway(RelayConfig config,{required String deviceId,required bool on,http.Client? client})async{
    final env=await _signed(deviceId,newCommandId(),'away',{'on':on});
    if(env!=null){await _sendSigned(config,env,client);return AwayState(on:on);}
    final (status,body)=await _send(config,'PUT','/v1/devices/away',{'deviceId':deviceId,'on':on},client);
    final away=status==200?AwayState.tryParse(body['away']):null;
    if(away!=null)return away;
    if(status==404)throw const ApprovalFailure('This relay does not support Away yet. Update the relay.');
    if(status==401||status==403)throw const ApprovalFailure('This phone is not allowed to change Away. Pair it again.');
    throw const ApprovalFailure('Could not change Away. Check the connection and try again.');
  }

  Future<(int,Map<String,dynamic>)> _send(RelayConfig config,String method,String path,Map<String,Object> payload,http.Client? client)async{
    if(!validRelayConfig(config.url,config.token))throw const ApprovalFailure('Connect to your relay first.');
    final owned=client==null,c=client??http.Client();
    try{
      final req=http.Request(method,Uri.parse(config.url).replace(path:path))
        ..followRedirects=false
        ..headers['Authorization']='Bearer ${config.token}'
        ..headers['Content-Type']='application/json'
        ..body=jsonEncode(payload);
      return await (()async{
        final response=await c.send(req);
        RelayClock.observe(response.headers);
        final bytes=BytesBuilder(copy:false);
        await for(final chunk in response.stream){
          if(bytes.length+chunk.length>8192)throw const ApprovalFailure('Unexpected response from the relay.');
          bytes.add(chunk);
        }
        Map<String,dynamic> body=const {};
        try{final v=jsonDecode(utf8.decode(bytes.takeBytes()));if(v is Map<String,dynamic>)body=v;}catch(_){}
        return (response.statusCode,body);
      })().timeout(const Duration(seconds:8),onTimeout:(){
        if(owned)c.close();
        throw const ApprovalFailure('The relay did not answer in time. Try again.');
      });
    }on ApprovalFailure{rethrow;}
    catch(_){throw const ApprovalFailure('Could not reach the relay. Check the connection and try again.');}
    finally{if(owned)c.close();}
  }
}

final approvalApiProvider=Provider<ApprovalApi>((ref)=>ApprovalApi(signer:ref.watch(commandSignerProvider),offline:(id)=>_offline(ref,id)));

bool _offline(Ref ref,String id){
  for(final d in ref.read(devicesProvider).valueOrNull??const <Device>[]){if(d.id==id)return !d.online;}
  return false;
}

/// Answers sent from this phone, by approvalId. Keeps the card in a
/// "Sent — waiting for PC" state until the next relay snapshot drops it.
final sentDecisionsProvider=StateProvider<Map<String,bool>>((_)=>const {});

/// Away changes in flight, by deviceId, so the switch moves immediately.
final pendingAwayProvider=StateProvider<Map<String,bool>>((_)=>const {});

/// Every pending, unexpired approval across PCs, soonest to expire first.
final pendingApprovalsProvider=Provider<List<(Device,Approval)>>((ref){
  if(ref.watch(configProvider)==null)return const [];
  final devices=ref.watch(devicesProvider).valueOrNull??const <Device>[];
  final now=RelayClock.now();
  final rows=[for(final d in devices) for(final a in d.approvals) if(!a.expired(now))(d,a)];
  rows.sort((x,y)=>x.$2.expiresAt.compareTo(y.$2.expiresAt));
  return rows;
});

/// Random UUID v4 for command ids (122 random bits from a secure source).
String newCommandId([Random? random]){
  final r=random??Random.secure();
  final b=List<int>.generate(16,(_)=>r.nextInt(256));
  b[6]=(b[6]&0x0f)|0x40;
  b[8]=(b[8]&0x3f)|0x80;
  String h(int i,int j)=>[for(var k=i;k<j;k++) b[k].toRadixString(16).padLeft(2,'0')].join();
  return '${h(0,4)}-${h(4,6)}-${h(6,8)}-${h(8,10)}-${h(10,16)}';
}

/// Commands to Claude Code sessions the phone runs on a PC (Remote control).
/// The relay only queues them; the PC decides whether to run them.
class RemoteApi extends ApprovalApi {
  /// Posts a sealed pairing request to the PC's mailbox on the relay
  /// (docs/51 §3). The relay only stores the opaque bytes for 5 minutes.
  Future<void> pair(RelayConfig config,{required String deviceId,required String request,http.Client? client})async{
    final (status,_)=await _send(config,'POST','/v1/pair/$deviceId',{'request':request},client);
    if(status==202)return;
    if(status==404)throw const PcNotOnRelay();
    if(status==429)throw const ApprovalFailure('Too many pairing requests are waiting for this PC. Try again in a few minutes.');
    if(status==401||status==403)throw const ApprovalFailure('This phone is not allowed to pair. Reconnect it to your relay.');
    throw const ApprovalFailure('Could not send the pairing request. Check the connection and try again.');
  }
  const RemoteApi({super.signer,super.offline});

  /// [agent]: claude-code (the default, not sent) or codex.
  Future<String> start(RelayConfig config,{required String deviceId,required String workspaceId,required String prompt,String agent='claude-code',String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'start','workspaceId':workspaceId,'prompt':prompt,if(agent!='claude-code')'agent':agent},client);

  Future<String> prompt(RelayConfig config,{required String deviceId,required String managedId,required String prompt,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'prompt','managedId':managedId,'prompt':prompt},client);

  Future<String> stop(RelayConfig config,{required String deviceId,required String managedId,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'stop','managedId':managedId},client);

  /// Task queue: add a prompt to a folder's queue (at most 20 waiting).
  Future<String> enqueue(RelayConfig config,{required String deviceId,required String workspaceId,required String prompt,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'enqueue','workspaceId':workspaceId,'prompt':prompt},client);

  /// Remove a task that has not started yet.
  Future<String> cancel(RelayConfig config,{required String deviceId,required String taskId,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'cancel','taskId':taskId},client);

  /// Move a waiting task to `position` (0-based among waiting tasks).
  Future<String> move(RelayConfig config,{required String deviceId,required String taskId,required int position,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'move','taskId':taskId,'position':position},client);

  Future<String> pause(RelayConfig config,{required String deviceId,required String workspaceId,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'pause','workspaceId':workspaceId},client);

  Future<String> resume(RelayConfig config,{required String deviceId,required String workspaceId,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'resume','workspaceId':workspaceId},client);

  /// Ask the PC for one file's diff. `file` must be one of the project's
  /// reported paths; the phone never sends anything else.
  Future<String> diff(RelayConfig config,{required String deviceId,required String projectId,required String file,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'diff','projectId':projectId,'file':file},client);

  /// One poll of `GET /v1/diffs/<commandId>`: the diff, or null while the PC
  /// has not answered yet.
  Future<DiffResult?> fetchDiff(RelayConfig config,String commandId,{String? deviceId,http.Client? client})async{
    final (status,raw)=await _poll(config,'/v1/diffs/',commandId,client);
    final body=await _unsealed(deviceId,commandId,status,raw);
    if(status==404&&body['error']=='not_ready')return null;
    if(status==200&&body['file'] is String&&body['text'] is String){
      return DiffResult(file:demoText(body['file'] as String),text:demoText(body['text'] as String),truncated:body['truncated']==true);
    }
    if(status==410)throw const ApprovalFailure('This diff expired. Open the file again.');
    if(status==403)throw const ApprovalFailure('This diff was requested by another phone.');
    throw const ApprovalFailure('Could not load the diff.');
  }

  /// Ask the PC for a session's recent conversation (no Remote control needed).
  Future<String> transcript(RelayConfig config,{required String deviceId,required String sessionKey,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'transcript','sessionKey':sessionKey},client);

  /// One poll of `GET /v1/transcripts/<commandId>`; null until the PC answers.
  Future<Transcript?> fetchTranscript(RelayConfig config,String commandId,{String? deviceId,http.Client? client})async{
    final (status,raw)=await _poll(config,'/v1/transcripts/',commandId,client);
    final body=await _unsealed(deviceId,commandId,status,raw);
    if(status==404&&body['error']=='not_ready')return null;
    if(status==200&&body['messages'] is List)return Transcript.tryParse(body)??(throw const ApprovalFailure('The conversation could not be read.'));
    if(status==410)throw const ApprovalFailure('This conversation request expired. Pull to reload.');
    if(status==403)throw const ApprovalFailure('This conversation was requested by another phone.');
    throw const ApprovalFailure('Could not load the conversation.');
  }

  /// Send the next prompt in a session that is open on the PC.
  Future<String> continueSession(RelayConfig config,{required String deviceId,required String sessionKey,required String prompt,String? commandId,http.Client? client})=>
    _command(config,{'deviceId':deviceId,'commandId':commandId??newCommandId(),'type':'continue','sessionKey':sessionKey,'prompt':prompt},client);

  /// A reply from a PC that seals what it sends (docs/51 step 4) is opened
  /// with this phone's keys after checking the pinned PC's signature. A reply
  /// that cannot be verified is never shown.
  Future<Map<String,dynamic>> _unsealed(String? deviceId,String commandId,int status,Map<String,dynamic> body)async{
    if(status!=200)return body;
    final s=signer;
    final pin=s==null||deviceId==null?null:(await s.pins.all())[deviceId];
    // A PC this phone paired with always seals its replies: a plain one came
    // from somewhere else and is not shown.
    if(pin!=null&&!body.containsKey('sealed'))throw const ApprovalFailure("Can't verify this PC's answer, so it is not shown.");
    if(!body.containsKey('sealed'))return body;
    if(s==null||pin==null)throw const ApprovalFailure('This PC encrypts what it sends. Pair face to face with it to read it here.');
    try{return await openReply(deviceId!,pin.keys.ed25519,await s.keys.loadOrCreate(),body,commandId:commandId);}
    on EnvelopeError{throw const ApprovalFailure("Can't verify this PC's answer, so it is not shown.");}
  }

  Future<(int,Map<String,dynamic>)> _poll(RelayConfig config,String prefix,String commandId,http.Client? client)async{
    if(!validRelayConfig(config.url,config.token))throw const ApprovalFailure('Connect to your relay first.');
    if(!RegExp(r'^[0-9a-f-]{36}$').hasMatch(commandId))throw const ApprovalFailure('Invalid request.');
    final owned=client==null,c=client??http.Client();
    try{
      final req=http.Request('GET',Uri.parse(config.url).replace(path:'$prefix$commandId'))
        ..followRedirects=false
        ..headers['Authorization']='Bearer ${config.token}';
      return await (()async{
        final response=await c.send(req);
        RelayClock.observe(response.headers);
        final bytes=BytesBuilder(copy:false);
        await for(final chunk in response.stream){
          if(bytes.length+chunk.length>512*1024)throw const ApprovalFailure('The answer is larger than expected.');
          bytes.add(chunk);
        }
        Map<String,dynamic> b=const {};
        try{final v=jsonDecode(utf8.decode(bytes.takeBytes()));if(v is Map<String,dynamic>)b=v;}catch(_){}
        return (response.statusCode,b);
      })().timeout(const Duration(seconds:8),onTimeout:(){if(owned)c.close();throw const ApprovalFailure('The relay did not answer in time.');});
    }on ApprovalFailure{rethrow;}
    catch(_){throw const ApprovalFailure('Could not reach the relay.');}
    finally{if(owned)c.close();}
  }

  Future<String> _command(RelayConfig config,Map<String,Object> body,http.Client? client)async{
    final p=body['prompt'];
    if(p is String&&(p.trim().isEmpty||p.length>4000))throw const ApprovalFailure('Write a prompt of up to 4,000 characters.');
    final fields={...body}..remove('deviceId')..remove('commandId')..remove('type');
    final env=await _signed(body['deviceId'] as String,body['commandId'] as String,body['type'] as String,fields);
    if(env!=null)return _sendSigned(config,env,client);
    final (status,res)=await _send(config,'POST','/v1/commands',body,client);
    if(status==202)return body['commandId'] as String;
    throw ApprovalFailure(_error(body['deviceId'],status,res));
  }
}

final remoteApiProvider=Provider<RemoteApi>((ref)=>RemoteApi(signer:ref.watch(commandSignerProvider),offline:(id)=>_offline(ref,id)));

/// Commands sent from this phone that the relay has not listed yet, by id,
/// so the UI can say "Sent" until the next snapshot shows their state.
final sentCommandsProvider=StateProvider<Map<String,({String deviceId,String type,String? managedId,DateTime sentAt})>>((_)=>const {});

/// All phone-started sessions across PCs, newest activity first.
final managedSessionsProvider=Provider<List<(Device,ManagedSession)>>((ref){
  if(ref.watch(configProvider)==null)return const [];
  final devices=ref.watch(devicesProvider).valueOrNull??const <Device>[];
  final rows=[for(final d in devices) for(final m in d.managed)(d,m)];
  rows.sort((a,b)=>b.$2.updatedAt.compareTo(a.$2.updatedAt));
  return rows;
});

/// A unified diff for one changed file, as the PC reported it.
class DiffResult {
  const DiffResult({required this.file,required this.text,required this.truncated});
  final String file,text;
  final bool truncated;
}

/// One line of a session's conversation, oldest first.
class TranscriptMessage {
  const TranscriptMessage({required this.role,required this.text,this.at});
  final String role,text;
  final DateTime? at;
}

class Transcript {
  const Transcript({required this.messages,required this.truncated});
  final List<TranscriptMessage> messages;
  final bool truncated;
  static Transcript? tryParse(Map<String,dynamic> v){
    final raw=v['messages'];
    if(raw is! List)return null;
    final out=<TranscriptMessage>[];
    for(final m in raw.take(60)){
      if(m is! Map||!const {'user','assistant','tool'}.contains(m['role'])||m['text'] is! String)continue;
      final at=m['at'];
      out.add(TranscriptMessage(role:m['role'] as String,text:demoText(m['text'] as String),at:at is int?DateTime.fromMillisecondsSinceEpoch(at).toLocal():null));
    }
    return Transcript(messages:out,truncated:v['truncated']==true);
  }
}
