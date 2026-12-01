import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/approvals.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import '../../shared/components.dart';
import '../approvals/approval_widgets.dart';
import '../remote/remote_widgets.dart';

/// The conversation of a session open on the PC: fetched on demand, read
/// here, and continued from here when the PC allows it. The PC runs the next
/// turn as a managed session; its card and any approval show inline.
class SessionChat extends ConsumerStatefulWidget {
  const SessionChat({super.key,required this.deviceId,required this.sessionKey,this.pollEvery=const Duration(seconds:1),this.giveUpAfter=const Duration(seconds:15)});
  final String deviceId,sessionKey;
  final Duration pollEvery,giveUpAfter;
  @override
  ConsumerState<SessionChat> createState()=>_SessionChatState();
}

class _SessionChatState extends ConsumerState<SessionChat> {
  Transcript? _transcript;
  String? _error;
  bool _loading=false,_sending=false;
  Timer? _timer;
  Completer<void>? _done;
  final _prompt=TextEditingController();
  /// When this phone last sent a prompt; the next idle managed turn after
  /// it reloads the chat.
  DateTime? _sentAt;
  /// The reply the chat was last re-fetched for (see build).
  String? _refetchedFor;
  Timer? _refetch;

  @override
  void initState(){
    super.initState();
    _prompt.addListener(()=>setState((){}));
    WidgetsBinding.instance.addPostFrameCallback((_)=>_load());
  }
  @override
  void dispose(){_timer?.cancel();_refetch?.cancel();_prompt.dispose();super.dispose();}

  Future<void> _load()async{
    _timer?.cancel();
    if(_done!=null&&!_done!.isCompleted)_done!.complete();
    final done=_done=Completer<void>();
    setState((){_loading=true;_error=null;});
    final config=ref.read(configProvider);
    if(config==null){setState((){_loading=false;_error='Connect to your relay first.';});return;}
    final api=ref.read(remoteApiProvider);
    try{
      final id=await api.transcript(config,deviceId:widget.deviceId,sessionKey:widget.sessionKey);
      // Give up after giveUpAfter, counted in polls so it follows the timer.
      var triesLeft=(widget.giveUpAfter.inMilliseconds/widget.pollEvery.inMilliseconds).ceil();
      var inFlight=false;
      _timer=Timer.periodic(widget.pollEvery,(timer)async{
        if(inFlight)return;
        if(triesLeft--<=0){
          timer.cancel();
          // A PC with Share conversations off never answers, so a timeout
          // means "not shared" unless the PC is plainly offline.
          final online=(ref.read(devicesProvider).valueOrNull??const <Device>[]).where((d)=>d.id==widget.deviceId).firstOrNull?.online;
          if(mounted)setState((){_loading=false;_error=online==false
            ?'The PC is offline, so the conversation cannot be loaded.'
            :'Conversations are not shared from this PC. Turn on Share conversations in Pygg Sync on the PC.';});
          if(!done.isCompleted)done.complete();
          return;
        }
        inFlight=true;
        try{
          final t=await api.fetchTranscript(config,id,deviceId:widget.deviceId);
          if(t!=null){timer.cancel();if(mounted)setState((){_transcript=t;_loading=false;});if(!done.isCompleted)done.complete();}
        }on ApprovalFailure catch(e){
          timer.cancel();
          if(mounted)setState((){_loading=false;_error=e.message;});
          if(!done.isCompleted)done.complete();
        }finally{inFlight=false;}
      });
    }on ApprovalFailure catch(e){
      if(mounted)setState((){_loading=false;_error=e.message;});
      if(!done.isCompleted)done.complete();
    }
    return done.future;
  }

  Future<void> _send(Device device)async{
    final config=ref.read(configProvider);
    final text=_prompt.text.trim();
    if(config==null||text.isEmpty)return;
    setState(()=>_sending=true);
    HapticFeedback.mediumImpact();
    try{
      final id=await ref.read(remoteApiProvider).continueSession(config,deviceId:device.id,sessionKey:widget.sessionKey,prompt:text);
      ref.read(sentCommandsProvider.notifier).update((m)=>{...m,id:(deviceId:device.id,type:'continue',managedId:null,sentAt:DateTime.now())});
      _prompt.clear();
      FocusScope.of(context).unfocus();
      setState((){_sentAt=DateTime.now();
        // Show the prompt right away; the reloaded transcript replaces it.
        _transcript=Transcript(messages:[...?_transcript?.messages,TranscriptMessage(role:'user',text:text,at:DateTime.now())],truncated:_transcript?.truncated??false);
      });
      ref.invalidate(devicesProvider);
    }on ApprovalFailure catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.message)));
    }finally{
      if(mounted)setState(()=>_sending=false);
    }
  }

  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    Device? device;ObservedSession? session;
    for(final d in ref.watch(devicesProvider).valueOrNull??const <Device>[]){
      if(d.id!=widget.deviceId)continue;
      device=d;
      for(final s in d.sessions){if(s.key==widget.sessionKey){session=s;break;}}
    }
    final managed=device?.managed.where((m)=>m.sessionKey==widget.sessionKey).firstOrNull;
    final approval=device?.approvalFor(widget.sessionKey);
    final busy=_sentAt!=null&&(managed==null||managed.canStop||managed.updatedAt.isBefore(_sentAt!));
    // The turn this phone started has ended: reload once.
    if(_sentAt!=null&&managed!=null&&managed.canContinue&&!managed.updatedAt.isBefore(_sentAt!)){
      _sentAt=null;
      WidgetsBinding.instance.addPostFrameCallback((_){if(mounted)_load();});
    }
    final settledReply=managed!=null&&managed.canContinue&&managed.lastMessage.isNotEmpty?managed.lastMessage
      :session!=null&&session.settled&&!session.waiting?session.lastReply:null;
    final messages=liveChat(compactTools(_transcript?.messages??const <TranscriptMessage>[]),
      pendingTool:approval?.tool??(managed!=null&&managed.status.startsWith('waiting')?'':null),settledReply:_transcript==null?null:settledReply);
    // The PC's snapshot can say Idle (with the reply) before Claude has
    // flushed that reply to the conversation file: fetch the chat again once.
    if(_transcript!=null&&settledReply!=null&&_refetchedFor!=settledReply&&!_loading&&messages.isNotEmpty&&identical(messages.last.text,settledReply)){
      _refetchedFor=settledReply;
      _refetch?.cancel();
      _refetch=Timer(const Duration(seconds:3),(){if(mounted)_load();});
    }
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Expanded(child:RefreshIndicator(onRefresh:_load,child:
        _error!=null&&messages.isEmpty
          ?ListView(padding:const EdgeInsets.all(Gap.lg),children:[EmptyPanel(icon:Icons.forum_outlined,title:'Conversation unavailable',message:_error!,action:OutlinedButton(onPressed:_load,child:const Text('Try again')))])
          :messages.isEmpty
            ?ListView(children:[SizedBox(height:240,child:Center(child:_loading
                ?Column(mainAxisSize:MainAxisSize.min,children:[const CircularProgressIndicator(),const SizedBox(height:Gap.md),Text('Asking the PC for the conversation…',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))])
                :Text('No messages yet.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))))])
            :ListView.builder(
              reverse:true,padding:const EdgeInsets.fromLTRB(Gap.md,Gap.md,Gap.md,Gap.md),
              itemCount:messages.length+(_transcript!.truncated?1:0),
              itemBuilder:(context,i){
                if(i==messages.length)return Padding(padding:const EdgeInsets.all(Gap.sm),child:Text('Earlier messages are not shown.',textAlign:TextAlign.center,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)));
                return _Bubble(message:messages[messages.length-1-i]);
              }))),
      if(busy||approval!=null||(managed!=null&&(managed.canStop||(managed.canContinue&&session?.canContinue!=true)))) Container(
        constraints:const BoxConstraints(maxHeight:360),
        decoration:BoxDecoration(border:Border(top:BorderSide(color:c.outlineVariant))),
        child:SingleChildScrollView(padding:const EdgeInsets.fromLTRB(Gap.md,Gap.sm,Gap.md,0),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          if(busy&&managed==null) Padding(padding:const EdgeInsets.symmetric(vertical:Gap.sm),child:Row(children:[
            const SizedBox(width:16,height:16,child:CircularProgressIndicator(strokeWidth:2)),const SizedBox(width:Gap.sm),
            Expanded(child:Text('Running on ${device?.name??'the PC'}…',style:t.bodyMedium)),
          ])),
          if(managed!=null&&device!=null) ManagedSessionCard(key:ValueKey(managed.managedId),device:device,session:managed)
          else if(approval!=null&&device!=null) ApprovalCard(key:ValueKey(approval.approvalId),device:device,approval:approval),
        ]))),
      _Composer(
        device:device,session:session,controller:_prompt,
        working:(managed!=null&&managed.canStop)||(session!=null&&session.observed&&(session.status=='running'||session.status.startsWith('waiting'))),
        continueAbove:managed!=null&&managed.canContinue&&session?.canContinue!=true,
        needsApproval:approval!=null||(managed!=null&&managed.status.startsWith('waiting')),
        enabled:!_sending&&!busy,sending:_sending,onSend:device==null?null:()=>_send(device!)),
    ]);
  }
}

class _Composer extends StatelessWidget {
  const _Composer({required this.device,required this.session,required this.controller,required this.enabled,required this.sending,required this.onSend,this.working=false,this.needsApproval=false,this.continueAbove=false});
  final Device? device;
  final ObservedSession? session;
  final TextEditingController controller;
  final bool enabled,sending;
  /// Claude is busy in this session, which is why it cannot be continued now.
  final bool working;
  /// Claude waits for an answer to the approval shown above.
  final bool needsApproval;
  /// The run started from this phone can be continued from its card above.
  final bool continueAbove;
  final VoidCallback? onSend;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final name=device?.name??'the PC';
    return SafeArea(top:false,child:Container(
      decoration:BoxDecoration(color:c.surfaceContainerLow,border:Border(top:BorderSide(color:c.outlineVariant))),
      padding:const EdgeInsets.fromLTRB(Gap.md,Gap.sm,Gap.sm,Gap.sm),
      child:session?.canContinue==true
        ?Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          if(session!.resumable) Padding(padding:const EdgeInsets.only(bottom:Gap.sm,right:Gap.sm),child:Row(children:[
            Icon(Icons.replay_rounded,size:16,color:c.tertiary),const SizedBox(width:Gap.sm),
            Expanded(child:Text(ObservedSession.resumeHint,style:t.bodySmall?.copyWith(color:c.tertiary,fontWeight:FontWeight.w600))),
          ])),
          Row(crossAxisAlignment:CrossAxisAlignment.end,children:[
            Expanded(child:TextField(controller:controller,enabled:enabled,minLines:1,maxLines:5,maxLength:4000,textCapitalization:TextCapitalization.sentences,
              decoration:InputDecoration(hintText:'Reply to ${session?.providerLabel??'Claude Code'} on $name',counterText:'',isDense:true))),
            const SizedBox(width:Gap.xs),
            IconButton.filled(tooltip:'Send',onPressed:enabled&&controller.text.trim().isNotEmpty?onSend:null,
              icon:sending?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2)):const Icon(Icons.send_rounded)),
          ]),
        ])
        :working
          ?Row(children:[
              needsApproval?Icon(Icons.pan_tool_alt_outlined,size:16,color:c.tertiary):const SizedBox(width:14,height:14,child:CircularProgressIndicator(strokeWidth:2)),const SizedBox(width:Gap.sm),
              Expanded(child:Text(needsApproval?'Claude is waiting for your answer above. You can reply when it finishes.':'Claude is working… you can reply when it finishes.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
            ])
          :Row(children:[
              Icon(Icons.lock_outline_rounded,size:16,color:c.onSurfaceVariant),const SizedBox(width:Gap.sm),
              Expanded(child:Text(continueAbove?'Continue this run with the Continue button above.':'Turn on Remote control and allow this folder in Pygg Sync on $name to reply from here.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
            ])));
  }
}

/// Consecutive tool lines become one, with repeats counted:
/// "Used Bash · Bash", "Used Edit" -> "Used Bash ×2 · Edit".
List<TranscriptMessage> compactTools(List<TranscriptMessage> messages){
  final out=<TranscriptMessage>[];
  List<String>? names;DateTime? at;
  void flush(){
    if(names==null)return;
    final counts=<String,int>{};
    for(final n in names!){counts[n]=(counts[n]??0)+1;}
    out.add(TranscriptMessage(role:'tool',text:'Used ${counts.entries.map((e)=>e.value>1?'${e.key} ×${e.value}':e.key).join(' · ')}',at:at));
    names=null;
  }
  for(final m in messages){
    if(m.role=='tool'&&m.text.startsWith('Used ')){
      (names??=<String>[]).addAll(m.text.substring(5).split(' · ').map((x)=>x.trim()).where((x)=>x.isNotEmpty));
      at=m.at;
      continue;
    }
    flush();
    out.add(m);
  }
  flush();
  return out;
}

class _Bubble extends StatefulWidget {
  const _Bubble({required this.message});
  final TranscriptMessage message;
  @override
  State<_Bubble> createState()=>_BubbleState();
}

class _BubbleState extends State<_Bubble> {
  static const _maxLines=14;
  bool _all=false;
  /// The first lines of a long message, with an open code fence closed.
  static String? _short(String text){
    final lines=text.split('\n');
    if(lines.length<=_maxLines&&text.length<=900)return null;
    var cut=lines.take(_maxLines).join('\n');
    if(cut.length>900)cut=cut.substring(0,900);
    if('```'.allMatches(cut).length.isOdd)cut='$cut\n```';
    return '$cut…';
  }
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final m=widget.message;
    if(m.role=='tool'){
      return Padding(padding:const EdgeInsets.symmetric(vertical:2,horizontal:Gap.sm),child:Row(children:[
        Icon(Icons.build_outlined,size:13,color:c.onSurfaceVariant),const SizedBox(width:6),
        Expanded(child:Text(m.text,maxLines:1,overflow:TextOverflow.ellipsis,style:t.labelSmall?.copyWith(color:c.onSurfaceVariant))),
      ]));
    }
    final short=_all?null:_short(m.text);
    final text=short??m.text;
    final mine=m.role=='user';
    return Align(alignment:mine?Alignment.centerRight:Alignment.centerLeft,child:ConstrainedBox(
      constraints:BoxConstraints(maxWidth:MediaQuery.sizeOf(context).width*.85),
      child:Container(
        margin:const EdgeInsets.symmetric(vertical:Gap.xs),
        padding:const EdgeInsets.fromLTRB(Gap.md,Gap.sm,Gap.md,Gap.sm),
        decoration:BoxDecoration(
          color:mine?c.primary.withValues(alpha:.14):c.surfaceContainer,
          borderRadius:BorderRadius.only(topLeft:const Radius.circular(14),topRight:const Radius.circular(14),
            bottomLeft:Radius.circular(mine?14:4),bottomRight:Radius.circular(mine?4:14)),
          border:Border.all(color:mine?c.primary.withValues(alpha:.3):c.outlineVariant)),
        child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          if(mine) SelectableText(text,style:t.bodyMedium) else MarkdownLite(text),
          if(short!=null||_all&&_short(m.text)!=null) TextButton(style:TextButton.styleFrom(padding:EdgeInsets.zero,minimumSize:const Size(48,36),tapTargetSize:MaterialTapTargetSize.padded),
            onPressed:()=>setState(()=>_all=!_all),child:Text(_all?'Show less':'Show all')),
          if(m.at!=null) Padding(padding:const EdgeInsets.only(top:2),child:Text(clockTime(m.at!),style:t.labelSmall?.copyWith(color:c.onSurfaceVariant))),
        ]))));
  }
}

/// Small Markdown subset for Claude's replies: ``` code blocks, headings,
/// bullets, **bold** and `inline code`. Everything else is plain text.
class MarkdownLite extends StatelessWidget {
  const MarkdownLite(this.text,{super.key});
  final String text;
  static final _inline=RegExp(r'(\*\*[^*\n]+\*\*|`[^`\n]+`|\[[^\]\n]+\]\([^)\n]*\))');
  List<InlineSpan> _spans(String s,TextStyle? base,TextStyle? code){
    final out=<InlineSpan>[];var i=0;
    for(final m in _inline.allMatches(s)){
      if(m.start>i)out.add(TextSpan(text:s.substring(i,m.start)));
      final g=m.group(0)!;
      out.add(g.startsWith('**')?TextSpan(text:g.substring(2,g.length-2),style:const TextStyle(fontWeight:FontWeight.w700))
        // Links show their text only; nothing on the phone can open PC paths.
        :g.startsWith('[')?TextSpan(text:g.substring(1,g.indexOf(']')),style:const TextStyle(decoration:TextDecoration.underline))
        :TextSpan(text:g.substring(1,g.length-1),style:code));
      i=m.end;
    }
    if(i<s.length)out.add(TextSpan(text:s.substring(i)));
    return out;
  }
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final base=t.bodyMedium?.copyWith(height:1.45);
    final code=mono(t.bodySmall)?.copyWith(color:c.primary,backgroundColor:c.surfaceContainerHighest);
    final parts=text.split('```');
    final blocks=<Widget>[];
    for(final (i,p) in parts.indexed){
      if(i.isOdd){
        final nl=p.indexOf('\n');
        final body=(nl>=0&&RegExp(r'^[A-Za-z0-9_+-]{0,20}$').hasMatch(p.substring(0,nl).trim())?p.substring(nl+1):p).trimRight();
        blocks.add(Container(width:double.infinity,margin:const EdgeInsets.symmetric(vertical:Gap.xs),padding:const EdgeInsets.all(Gap.sm),
          decoration:BoxDecoration(color:c.surfaceContainerHighest,borderRadius:BorderRadius.circular(6)),
          child:SingleChildScrollView(scrollDirection:Axis.horizontal,child:SelectableText(body,style:mono(t.bodySmall)?.copyWith(height:1.4)))));
        continue;
      }
      for(final line in p.split('\n')){
        if(line.trim().isEmpty)continue;
        final h=RegExp(r'^#{1,6}\s+').firstMatch(line);
        final bullet=RegExp(r'^\s*[-*]\s+').firstMatch(line);
        if(h!=null){blocks.add(Padding(padding:const EdgeInsets.only(top:Gap.xs),child:Text.rich(TextSpan(children:_spans(line.substring(h.end),base,code)),style:base?.copyWith(fontWeight:FontWeight.w700))));continue;}
        if(bullet!=null){blocks.add(Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text('•  ',style:base),Expanded(child:Text.rich(TextSpan(children:_spans(line.substring(bullet.end),base,code)),style:base))]));continue;}
        blocks.add(Text.rich(TextSpan(children:_spans(line,base,code)),style:base));
      }
    }
    return SelectionArea(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:blocks));
  }
}

/// The chat as it is now, not only as the conversation file says:
/// - while Claude waits for an approval, its last tool line is a request
///   ("Wants to use Write · waiting for you"), not something it did;
/// - once the session settled, its last reply shows even if the file has not
///   caught up yet.
List<TranscriptMessage> liveChat(List<TranscriptMessage> messages,{String? pendingTool,String? settledReply}){
  final out=[...messages];
  if(pendingTool!=null&&out.isNotEmpty&&out.last.role=='tool'&&out.last.text.startsWith('Used ')){
    final tool=pendingTool.isEmpty?out.last.text.substring(5).split(' · ').last.split(' ×').first:pendingTool;
    out[out.length-1]=TranscriptMessage(role:'tool',text:'Wants to use $tool · waiting for you',at:out.last.at);
  }
  final reply=settledReply?.trim();
  if(pendingTool==null&&reply!=null&&reply.isNotEmpty){
    final lastAssistant=out.lastWhere((m)=>m.role=='assistant',orElse:()=>const TranscriptMessage(role:'',text:''));
    final lastUser=out.lastIndexWhere((m)=>m.role=='user');
    final answered=out.lastIndexWhere((m)=>m.role=='assistant')>lastUser;
    String head(String x)=>x.replaceAll(RegExp(r'\s+'),' ').trim();
    final h=head(reply);
    if(!answered||!head(lastAssistant.text).startsWith(h.substring(0,h.length<60?h.length:60))){
      out.add(TranscriptMessage(role:'assistant',text:settledReply!));
    }
  }
  return out;
}
