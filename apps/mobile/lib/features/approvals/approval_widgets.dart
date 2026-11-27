import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/approvals.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import '../../shared/components.dart';
import '../sessions/observed_session_detail.dart';

/// `4:59`, `0:07`. Never negative.
String countdownText(Duration d){
  final s=d.isNegative?0:d.inSeconds;
  return '${s~/60}:${(s%60).toString().padLeft(2,'0')}';
}

/// A Claude Code permission prompt forwarded from a PC: what it wants to run,
/// how long is left, and Deny / Allow. After answering it waits for the PC to
/// pick the answer up (the relay drops the request from the next snapshot).
class ApprovalCard extends ConsumerStatefulWidget {
  const ApprovalCard({super.key,required this.device,required this.approval,this.showSession=false});
  final Device device;
  final Approval approval;
  /// On Home: show which project/session it belongs to and link to it.
  final bool showSession;
  @override
  ConsumerState<ApprovalCard> createState()=>_ApprovalCardState();
}

class _ApprovalCardState extends ConsumerState<ApprovalCard> {
  Timer? _tick;
  bool _busy=false;
  String? _gone;
  /// AskUserQuestion picks, by question index.
  final _picks=<int,Set<String>>{};
  @override
  void initState(){
    super.initState();
    _tick=Timer.periodic(const Duration(seconds:1),(_){if(mounted)setState((){});});
  }
  @override
  void dispose(){_tick?.cancel();super.dispose();}

  Future<void> _answer(bool allow,{Map<String,String>? answers,RememberOption? remember})async{
    final a=widget.approval;
    if(allow&&answers==null&&remember==null){
      final ok=await showDialog<bool>(context:context,builder:(context){
        final t=Theme.of(context).textTheme;
        return AlertDialog(
          title:Text('Allow ${a.tool}?'),
          content:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text('${a.providerLabel} on ${widget.device.name} will run this once.',style:t.bodyMedium),
            if(a.summary.isNotEmpty)...[const SizedBox(height:Gap.md),Text(a.summary,style:mono(t.bodySmall),maxLines:6,overflow:TextOverflow.ellipsis)],
          ]),
          actions:[
            TextButton(onPressed:()=>Navigator.pop(context,false),child:const Text('Cancel')),
            FilledButton(onPressed:()=>Navigator.pop(context,true),child:const Text('Allow')),
          ]);
      });
      if(ok!=true||!mounted)return;
    }
    final config=ref.read(configProvider);
    if(config==null)return;
    setState(()=>_busy=true);
    allow?HapticFeedback.mediumImpact():HapticFeedback.lightImpact();
    try{
      await ref.read(approvalApiProvider).decide(config,deviceId:widget.device.id,approvalId:a.approvalId,allow:allow,answers:answers,approval:a,remember:remember?.scope);
      ref.read(sentDecisionsProvider.notifier).update((m)=>{...m,a.approvalId:allow});
      ref.invalidate(devicesProvider);
      if(remember!=null&&mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text("Allowed. ${widget.device.name} won't ask again while you're away for: ${remember.label}")));
    }on ApprovalFailure catch(e){
      if(!mounted)return;
      if(e.gone)setState(()=>_gone=e.message);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.message)));
    }finally{
      if(mounted)setState(()=>_busy=false);
    }
  }

  /// "Always allow…": the PC's own options, one tap = Allow + remember it.
  Future<void> _alwaysAllow()async{
    final a=widget.approval;
    final picked=await showModalBottomSheet<RememberOption>(context:context,showDragHandle:true,builder:(context){
      final t=Theme.of(context).textTheme;
      final c=Theme.of(context).colorScheme;
      return SafeArea(child:Padding(padding:const EdgeInsets.fromLTRB(Gap.lg,0,Gap.lg,Gap.lg),child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Text('Always allow',style:t.titleLarge),
        const SizedBox(height:Gap.xs),
        Text('Allows this request now, and ${a.providerLabel} on ${widget.device.name} stops asking for the same thing while you are away. You can remove it on the PC: Pygg Sync › Phone › Always allowed.',
          style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
        const SizedBox(height:Gap.md),
        for(final o in a.remember) ListTile(contentPadding:EdgeInsets.zero,
          leading:Icon(o.scope=='session'?Icons.chat_bubble_outline_rounded:Icons.folder_outlined),
          title:Text(o.label),subtitle:Text(o.scope=='session'?'For this session':'For this project'),
          trailing:const Icon(Icons.chevron_right),onTap:()=>Navigator.pop(context,o)),
        const SizedBox(height:Gap.sm),
        TextButton(onPressed:()=>Navigator.pop(context),child:const Text('Cancel')),
      ])));
    });
    if(picked!=null&&mounted)await _answer(true,remember:picked);
  }

  bool get _allAnswered{
    final qs=widget.approval.questions??const [];
    for(var i=0;i<qs.length;i++){if((_picks[i]??const {}).isEmpty)return false;}
    return true;
  }
  void _sendAnswers(){
    final qs=widget.approval.questions!;
    _answer(true,answers:{for(var i=0;i<qs.length;i++) qs[i].question:qs[i].answerFor(_picks[i]??const {})});
  }
  void _pick(int i,ApprovalQuestion q,String label){
    HapticFeedback.selectionClick();
    setState((){
      final cur={...?_picks[i]};
      if(q.multiSelect){if(!cur.remove(label))cur.add(label);}else{cur..clear()..add(label);}
      _picks[i]=cur;
    });
  }

  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final a=widget.approval;
    final questions=a.questions;
    final sent=ref.watch(sentDecisionsProvider)[a.approvalId];
    final left=a.remaining();
    final expired=left.isNegative;
    final session=widget.device.sessions.where((s)=>s.key==a.sessionKey).firstOrNull;
    final closed=sent!=null||expired||_gone!=null;
    return Panel(accent:closed?null:c.tertiary,padding:const EdgeInsets.all(Gap.lg),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Row(children:[
        Expanded(child:Text(sent!=null?'Answer sent'
            :questions!=null?'Claude asks: ${questions.first.header.isNotEmpty?questions.first.header:questions.first.question}'
            :'Needs your approval',
          maxLines:2,overflow:TextOverflow.ellipsis,style:t.titleSmall?.copyWith(color:closed?c.onSurfaceVariant:c.tertiary))),
        if(!closed) Text(countdownText(left),style:mono(t.titleSmall)?.copyWith(color:left.inSeconds<60?c.error:c.onSurfaceVariant)),
      ]),
      Padding(padding:const EdgeInsets.only(top:4),child:Row(children:[
        AgentLogo(provider:a.provider??'claude-code',label:a.providerLabel,size:16),const SizedBox(width:6),
        Flexible(child:Text(questions==null?'${a.providerLabel} wants to run this':'${a.providerLabel} asks',style:t.bodySmall?.copyWith(color:c.onSurface,fontWeight:FontWeight.w600))),
      ])),
      if(widget.showSession) InkWell(
        onTap:session==null?null:()=>Navigator.of(context,rootNavigator:true).push(MaterialPageRoute<void>(builder:(_)=>ObservedSessionDetailPage(deviceId:widget.device.id,sessionKey:a.sessionKey))),
        child:Padding(padding:const EdgeInsets.only(top:2),child:Text('${session?.title??a.providerLabel} · ${widget.device.name}',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)))),
      const SizedBox(height:Gap.md),
      if(questions!=null)
        for(final (i,q) in questions.indexed) _QuestionBlock(question:q,picked:_picks[i]??const {},enabled:!closed&&!_busy,onPick:(label)=>_pick(i,q,label),last:i==questions.length-1)
      else ...[
      Container(padding:const EdgeInsets.symmetric(horizontal:Gap.sm,vertical:Gap.xs),
        decoration:BoxDecoration(color:c.surfaceContainerHighest,borderRadius:BorderRadius.circular(6),border:Border.all(color:c.outlineVariant)),
        child:Text(a.tool,style:mono(t.labelLarge)?.copyWith(color:c.onSurface))),
      const SizedBox(height:Gap.sm),
      Container(width:double.infinity,padding:const EdgeInsets.all(Gap.md),
        decoration:BoxDecoration(color:c.surfaceContainerLowest,borderRadius:BorderRadius.circular(8),border:Border.all(color:c.outlineVariant)),
        child:a.summary.isEmpty
          ?Text('No details reported for this request.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))
          :SelectableText(a.summary,style:mono(t.bodySmall)?.copyWith(color:c.onSurface,height:1.4))),
      ],
      const SizedBox(height:Gap.md),
      if(sent!=null) Row(children:[
        Icon(sent?Icons.check_circle_outline_rounded:Icons.block_rounded,size:18,color:sent?c.primary:c.error),
        const SizedBox(width:Gap.sm),
        Expanded(child:Text(questions!=null
            ?(sent?'Answers sent, waiting for ${widget.device.name} to pick them up':'Left for you to answer on ${widget.device.name}')
            :'${sent?'Allowed':'Denied'} · sent, waiting for ${widget.device.name} to pick it up',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))),
      ])
      else if(_gone!=null) Text(_gone!,style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))
      else if(expired) Text('Expired. ${widget.device.name} asks on screen as usual.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))
      else if(questions!=null) Row(children:[
        Expanded(child:OutlinedButton(
          onPressed:_busy?null:()=>_answer(false),
          style:OutlinedButton.styleFrom(minimumSize:const Size(0,52)),
          child:const Text('Answer on PC'))),
        const SizedBox(width:Gap.md),
        Expanded(child:FilledButton.icon(
          onPressed:_busy||!_allAnswered?null:_sendAnswers,
          style:FilledButton.styleFrom(minimumSize:const Size(0,52)),
          icon:_busy?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2)):const Icon(Icons.send_rounded),
          label:const Text('Send answers'))),
      ])
      else Row(children:[
        Expanded(child:OutlinedButton.icon(
          onPressed:_busy?null:()=>_answer(false),
          style:OutlinedButton.styleFrom(foregroundColor:c.error,side:BorderSide(color:c.error.withValues(alpha:.5)),minimumSize:const Size(0,52)),
          icon:const Icon(Icons.close_rounded),label:const Text('Deny'))),
        const SizedBox(width:Gap.md),
        Expanded(child:FilledButton.icon(
          onPressed:_busy?null:()=>_answer(true),
          style:FilledButton.styleFrom(minimumSize:const Size(0,52)),
          icon:_busy?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2)):const Icon(Icons.check_rounded),
          label:const Text('Allow'))),
      ]),
      if(questions==null&&a.remember.isNotEmpty) Align(alignment:Alignment.centerRight,child:TextButton.icon(
        onPressed:_busy?null:_alwaysAllow,icon:const Icon(Icons.done_all_rounded,size:18),label:const Text('Always allow…'))),
    ]));
  }
}

/// One AskUserQuestion item: the question, its header, and its options as
/// radio rows (single choice) or checkbox rows (multi-select).
class _QuestionBlock extends StatelessWidget {
  const _QuestionBlock({required this.question,required this.picked,required this.enabled,required this.onPick,this.last=false});
  final ApprovalQuestion question;
  final Set<String> picked;
  final bool enabled,last;
  final ValueChanged<String> onPick;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return Padding(padding:EdgeInsets.only(bottom:last?0:Gap.lg),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      if(question.header.isNotEmpty) Padding(padding:const EdgeInsets.only(bottom:Gap.xs),child:Text(question.header.toUpperCase(),style:t.labelSmall?.copyWith(color:c.onSurfaceVariant,letterSpacing:.6))),
      Text(question.question,style:t.bodyLarge?.copyWith(fontWeight:FontWeight.w600)),
      if(question.multiSelect) Padding(padding:const EdgeInsets.only(top:2),child:Text('Pick one or more',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
      const SizedBox(height:Gap.sm),
      for(final o in question.options) _OptionRow(option:o,multi:question.multiSelect,selected:picked.contains(o.label),onTap:enabled?()=>onPick(o.label):null),
    ]));
  }
}

class _OptionRow extends StatelessWidget {
  const _OptionRow({required this.option,required this.multi,required this.selected,required this.onTap});
  final QuestionOption option;
  final bool multi,selected;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final icon=multi
        ?(selected?Icons.check_box_rounded:Icons.check_box_outline_blank_rounded)
        :(selected?Icons.radio_button_checked_rounded:Icons.radio_button_unchecked_rounded);
    return Semantics(checked:selected,inMutuallyExclusiveGroup:!multi,label:option.label,button:true,excludeSemantics:true,child:Padding(padding:const EdgeInsets.only(bottom:Gap.xs),child:Material(
      color:selected?c.primary.withValues(alpha:.10):c.surfaceContainerLowest,
      shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(8),side:BorderSide(color:selected?c.primary.withValues(alpha:.5):c.outlineVariant)),
      child:InkWell(borderRadius:BorderRadius.circular(8),onTap:onTap,child:Padding(padding:const EdgeInsets.symmetric(horizontal:Gap.md,vertical:Gap.sm+2),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Icon(icon,size:20,color:selected?c.primary:c.onSurfaceVariant),
        const SizedBox(width:Gap.md),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(option.label,style:t.bodyMedium?.copyWith(fontWeight:FontWeight.w600)),
          if(option.description.isNotEmpty) Padding(padding:const EdgeInsets.only(top:2),child:Text(option.description,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
        ])),
      ]))))));
  }
}

/// Per-PC "Away" switch. On: Claude Code permission prompts on that PC wait up
/// to five minutes for an answer here. Off: the PC asks on screen as usual.
class AwayTile extends ConsumerWidget {
  const AwayTile({super.key,required this.device,this.dense=false});
  final Device device;
  final bool dense;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final away=device.away;
    if(away==null){
      return Padding(padding:const EdgeInsets.symmetric(vertical:Gap.sm),child:Text('Approving from the phone needs an updated relay and PC agent.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)));
    }
    final pending=ref.watch(pendingAwayProvider)[device.id];
    final on=pending??away.on;
    Future<void> change(bool next)async{
      final config=ref.read(configProvider);
      if(config==null)return;
      HapticFeedback.selectionClick();
      ref.read(pendingAwayProvider.notifier).update((m)=>{...m,device.id:next});
      try{
        await ref.read(approvalApiProvider).setAway(config,deviceId:device.id,on:next);
        ref.invalidate(devicesProvider);
        await ref.read(devicesProvider.future).catchError((Object _)=>const <Device>[]);
      }on ApprovalFailure catch(e){
        if(context.mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.message)));
      }finally{
        ref.read(pendingAwayProvider.notifier).update((m)=>{...m}..remove(device.id));
      }
    }
    return Semantics(toggled:on,label:'Away, approve from phone, ${device.name}',excludeSemantics:true,child:InkWell(
      onTap:pending!=null?null:()=>change(!on),
      child:Padding(padding:EdgeInsets.symmetric(vertical:dense?Gap.sm:Gap.md),child:Row(children:[
        Icon(on?Icons.phonelink_ring_rounded:Icons.desktop_windows_outlined,size:20,color:on?c.tertiary:c.onSurfaceVariant),
        const SizedBox(width:Gap.md),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(dense?'Away on ${device.name}':'Away — approve from phone',style:t.titleSmall),
          const SizedBox(height:2),
          Text(on
              ?'Claude Code permission prompts on ${device.name} wait up to 5 min for you here.'
              :'${device.name} asks on screen as usual.',
            style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
        ])),
        const SizedBox(width:Gap.sm),
        Switch(value:on,onChanged:pending!=null?null:change),
      ]))));
  }
}
