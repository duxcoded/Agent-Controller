import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/approvals.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import '../../shared/components.dart';
import '../approvals/approval_widgets.dart';
import 'queue_widgets.dart';
import '../sessions/session_chat.dart' show MarkdownLite;

/// Everything for running Claude Code on one PC from the phone: why it is
/// unavailable, or the Run form, recent command states and the sessions it
/// started.
class RemoteControlSection extends ConsumerWidget {
  const RemoteControlSection({super.key,required this.device});
  final Device device;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    if(!device.remoteControl){
      return Panel(child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Icon(Icons.power_settings_new_rounded,size:20,color:c.onSurfaceVariant),
        const SizedBox(width:Gap.md),
        Expanded(child:Text('Turn on Remote control in Pygg Sync on ${device.name} to start Claude Code or Codex from this phone. It stays off until you enable it there.',
          style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))),
      ]));
    }
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Panel(child:RunForm(device:device)),
      CommandStatusList(device:device),
      for(final w in device.workspaces) QueueCard(key:ValueKey('${device.id}/${w.id}'),device:device,workspace:w),
      for(final m in device.managed) ManagedSessionCard(key:ValueKey(m.managedId),device:device,session:m),
    ]);
  }
}

/// Unsent prompts by PC, so closing the sheet or leaving the page does not
/// lose what was typed. Kept in memory only, cleared once sent.
final runDraftProvider=StateProvider<Map<String,String>>((_)=>const {});

/// Folder picker, prompt and Run. Only folders the PC allowed are offered;
/// the phone never sends a path.
class RunForm extends ConsumerStatefulWidget {
  const RunForm({super.key,required this.device,this.onSent,this.agent='claude-code'});
  final Device device;
  /// claude-code or codex.
  final String agent;
  final VoidCallback? onSent;
  @override
  ConsumerState<RunForm> createState()=>_RunFormState();
}

class _RunFormState extends ConsumerState<RunForm> {
  final _prompt=TextEditingController();
  String? _workspace;
  bool _busy=false;
  @override
  void initState(){
    super.initState();
    _prompt.text=ref.read(runDraftProvider)[widget.device.id]??'';
    _prompt.addListener((){
      setState((){});
      final id=widget.device.id,text=_prompt.text;
      Future.microtask((){if(mounted)ref.read(runDraftProvider.notifier).update((m)=>{...m,id:text});});
    });
    if(widget.device.workspaces.isNotEmpty)_workspace=widget.device.workspaces.first.id;
  }
  @override
  void dispose(){_prompt.dispose();super.dispose();}

  Future<void> _run()async{
    final config=ref.read(configProvider);
    final ws=_workspace;
    if(config==null||ws==null)return;
    setState(()=>_busy=true);
    HapticFeedback.mediumImpact();
    try{
      final id=await ref.read(remoteApiProvider).start(config,deviceId:widget.device.id,workspaceId:ws,prompt:_prompt.text.trim(),agent:widget.agent);
      ref.read(sentCommandsProvider.notifier).update((m)=>{...m,id:(deviceId:widget.device.id,type:'start',managedId:null,sentAt:DateTime.now())});
      ref.invalidate(devicesProvider);
      _prompt.clear();
      ref.read(runDraftProvider.notifier).update((m)=>{...m}..remove(widget.device.id));
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('Sent to ${widget.device.name}. Claude starts when the PC picks it up.')));
      widget.onSent?.call();
    }on ApprovalFailure catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.message)));
    }finally{
      if(mounted)setState(()=>_busy=false);
    }
  }

  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final ws=widget.device.workspaces;
    if(ws.isEmpty){
      return Text('No folders are allowed yet. Add one under Remote control in Pygg Sync on ${widget.device.name}.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant));
    }
    final ready=!_busy&&_workspace!=null&&_prompt.text.trim().isNotEmpty;
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Text('Folder',style:t.labelMedium?.copyWith(color:c.onSurfaceVariant)),
      const SizedBox(height:Gap.xs),
      Wrap(spacing:Gap.sm,runSpacing:Gap.sm,children:[
        for(final w in ws) ChoiceChip(
          showCheckmark:false,selected:_workspace==w.id,
          avatar:Icon(Icons.folder_outlined,size:16,color:_workspace==w.id?c.onPrimaryContainer:c.onSurfaceVariant),
          label:Text(w.name,style:mono(t.labelLarge)),
          onSelected:_busy?null:(_){HapticFeedback.selectionClick();setState(()=>_workspace=w.id);}),
      ]),
      const SizedBox(height:Gap.md),
      TextField(controller:_prompt,enabled:!_busy,minLines:3,maxLines:8,maxLength:4000,
        textCapitalization:TextCapitalization.sentences,
        decoration:InputDecoration(labelText:'What should ${widget.agent=='codex'?'Codex':'Claude'} do?',alignLabelWithHint:true,
          helperText:'Runs with your usual ${widget.agent=='codex'?'Codex':'Claude Code'} permission rules. Anything that needs permission asks this phone.',helperMaxLines:3)),
      const SizedBox(height:Gap.sm),
      FilledButton.icon(onPressed:ready?_run:null,
        icon:_busy?const SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2)):const Icon(Icons.play_arrow_rounded),
        label:Text('Run on ${widget.device.name}')),
    ]);
  }
}

/// Recent commands from this phone that are still on their way or did not
/// work, in plain words. Successful ones disappear into the session cards.
class CommandStatusList extends ConsumerWidget {
  const CommandStatusList({super.key,required this.device});
  final Device device;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final listed={for(final cmd in device.commands) cmd.commandId};
    final local=[for(final e in ref.watch(sentCommandsProvider).entries)
      if(e.value.deviceId==device.id&&!listed.contains(e.key)&&DateTime.now().difference(e.value.sentAt).inMinutes<3) e.value];
    final relay=[...device.commands.where((cmd)=>cmd.pending||cmd.problem!=null)]..sort((a,b)=>b.createdAt.compareTo(a.createdAt));
    final rows=<Widget>[
      for(final l in local) _line(context,Icons.schedule_send_rounded,c.onSurfaceVariant,'${_typeLabel(l.type)} · sent, waiting for ${device.name}'),
      for(final cmd in relay.take(3)) cmd.pending
        ?_line(context,Icons.schedule_send_rounded,c.onSurfaceVariant,'${_typeLabel(cmd.type)} · ${cmd.state=='delivered'?'picked up by':'waiting for'} ${device.name}')
        :_line(context,Icons.error_outline_rounded,c.error,'${_typeLabel(cmd.type)} · ${cmd.problem}'),
    ];
    if(rows.isEmpty)return const SizedBox.shrink();
    return Padding(padding:const EdgeInsets.only(bottom:Gap.md),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:rows.map((r)=>DefaultTextStyle.merge(style:t.bodySmall,child:r)).toList()));
  }
  static String _typeLabel(String type)=>const {'start':'New task','prompt':'Follow-up','stop':'Stop','enqueue':'Queued task','cancel':'Cancel','move':'Reorder','pause':'Pause','resume':'Resume'}[type]??type;
  Widget _line(BuildContext context,IconData icon,Color color,String text)=>Padding(padding:const EdgeInsets.only(bottom:Gap.xs),child:Row(children:[
    Icon(icon,size:16,color:color),const SizedBox(width:Gap.sm),
    Expanded(child:Text(text,style:Theme.of(context).textTheme.bodySmall?.copyWith(color:color==Theme.of(context).colorScheme.error?color:Theme.of(context).colorScheme.onSurfaceVariant))),
  ]));
}

/// One session the phone started: state, current tool, Claude's last reply,
/// and Continue / Stop. Permission prompts for it show as a normal approval.
class ManagedSessionCard extends ConsumerStatefulWidget {
  const ManagedSessionCard({super.key,required this.device,required this.session,this.showDevice=false});
  final Device device;
  final ManagedSession session;
  final bool showDevice;
  @override
  ConsumerState<ManagedSessionCard> createState()=>_ManagedSessionCardState();
}

class _ManagedSessionCardState extends ConsumerState<ManagedSessionCard> {
  bool _busy=false;

  bool get _pending{
    final id=widget.session.managedId;
    if(widget.device.commands.any((cmd)=>cmd.managedId==id&&cmd.pending&&cmd.type!='start'))return true;
    final listed={for(final cmd in widget.device.commands) cmd.commandId};
    return ref.watch(sentCommandsProvider).entries.any((e)=>e.value.managedId==id&&!listed.contains(e.key)&&DateTime.now().difference(e.value.sentAt).inMinutes<3);
  }

  Future<void> _send(Future<String> Function(RelayConfig) call,String type)async{
    final config=ref.read(configProvider);
    if(config==null)return;
    setState(()=>_busy=true);
    try{
      final id=await call(config);
      ref.read(sentCommandsProvider.notifier).update((m)=>{...m,id:(deviceId:widget.device.id,type:type,managedId:widget.session.managedId,sentAt:DateTime.now())});
      ref.invalidate(devicesProvider);
    }on ApprovalFailure catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.message)));
    }finally{
      if(mounted)setState(()=>_busy=false);
    }
  }

  Future<void> _continue()async{
    final text=await showModalBottomSheet<String>(context:context,isScrollControlled:true,showDragHandle:true,useSafeArea:true,
      builder:(_)=>_PromptSheet(title:'Continue in ${_folder()}'));
    if(text==null||!mounted)return;
    HapticFeedback.mediumImpact();
    await _send((cfg)=>ref.read(remoteApiProvider).prompt(cfg,deviceId:widget.device.id,managedId:widget.session.managedId,prompt:text),'prompt');
  }

  Future<void> _stop()async{
    final ok=await showDialog<bool>(context:context,builder:(context)=>AlertDialog(
      title:const Text('Stop this session?'),
      content:Text('Claude stops working in ${_folder()} on ${widget.device.name}. Changes already made stay.'),
      actions:[
        TextButton(onPressed:()=>Navigator.pop(context,false),child:const Text('Cancel')),
        FilledButton(style:FilledButton.styleFrom(backgroundColor:Theme.of(context).colorScheme.error),onPressed:()=>Navigator.pop(context,true),child:const Text('Stop')),
      ]));
    if(ok!=true||!mounted)return;
    HapticFeedback.mediumImpact();
    await _send((cfg)=>ref.read(remoteApiProvider).stop(cfg,deviceId:widget.device.id,managedId:widget.session.managedId),'stop');
  }

  String _folder()=>widget.device.workspace(widget.session.workspaceId)?.name??'this folder';

  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final m=widget.session;
    final running=m.status=='running'||m.status=='starting';
    final tone=m.status=='waiting_approval'?c.tertiary:m.status=='failed'?c.error:null;
    final approval=m.sessionKey==null?null:widget.device.approvalFor(m.sessionKey!);
    final pending=_pending;
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      if(approval!=null) ApprovalCard(key:ValueKey(approval.approvalId),device:widget.device,approval:approval),
      Panel(accent:tone,child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Row(children:[
              AgentLogo(provider:m.agent,size:16),const SizedBox(width:Gap.xs),
              Flexible(child:Text(_folder(),style:mono(t.titleSmall),overflow:TextOverflow.ellipsis)),
            ]),
            const SizedBox(height:2),
            Text('${widget.showDevice?'${widget.device.name} · ':''}started from phone · updated ${clockTime(m.updatedAt)}',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
          ])),
          const SizedBox(width:Gap.sm),
          StatusPill(m.label,active:running,live:running,color:tone),
        ]),
        if(running&&m.activity!=null)...[
          const SizedBox(height:Gap.sm),
          Row(children:[
            Icon(Icons.bolt_rounded,size:15,color:c.primary),const SizedBox(width:4),
            Text('Using ',style:t.bodyMedium),
            Flexible(child:Text(toolName(m.activity!),style:mono(t.bodyMedium)?.copyWith(color:c.primary),overflow:TextOverflow.ellipsis)),
          ]),
        ],
        const SizedBox(height:Gap.md),
        if(m.lastMessage.isEmpty)
          Text(running?'Claude is working. Its reply appears here when the turn ends.':'No reply reported.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))
        else
          // No scroll box inside the page: a long reply is clipped with "Show
          // all", so swiping always scrolls the page.
          Container(width:double.infinity,
            decoration:BoxDecoration(color:c.surfaceContainerLowest,borderRadius:BorderRadius.circular(8),border:Border.all(color:c.outlineVariant)),
            padding:const EdgeInsets.all(Gap.md),
            child:CollapsedReply(m.lastMessage)),
        const SizedBox(height:Gap.md),
        if(pending) Row(children:[
          Icon(Icons.schedule_send_rounded,size:16,color:c.onSurfaceVariant),const SizedBox(width:Gap.sm),
          Expanded(child:Text('Sent, waiting for ${widget.device.name}',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
        ])
        else Row(children:[
          if(m.canStop) Expanded(child:OutlinedButton.icon(onPressed:_busy?null:_stop,
            style:OutlinedButton.styleFrom(foregroundColor:c.error,side:BorderSide(color:c.error.withValues(alpha:.5))),
            icon:const Icon(Icons.stop_rounded),label:const Text('Stop'))),
          if(m.canContinue) Expanded(child:FilledButton.tonalIcon(onPressed:_busy?null:_continue,
            icon:const Icon(Icons.reply_rounded),label:const Text('Continue'))),
        ]),
      ])),
    ]);
  }
}

/// Claude's reply: plain text, with ``` fenced blocks in monospace.
class ReplyText extends StatelessWidget {
  const ReplyText(this.text,{super.key});
  final String text;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final parts=text.split('```');
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      for(final (i,p) in parts.indexed)
        if(i.isOdd)
          Container(margin:const EdgeInsets.symmetric(vertical:Gap.xs),padding:const EdgeInsets.all(Gap.sm),
            decoration:BoxDecoration(color:c.surfaceContainerHighest,borderRadius:BorderRadius.circular(6)),
            child:SelectableText(_stripLang(p),style:mono(t.bodySmall)?.copyWith(height:1.4)))
        else if(p.trim().isNotEmpty)
          SelectableText(p.trim().replaceAllMapped(RegExp(r'\[([^\]\n]+)\]\([^)\n]*\)'),(m)=>m.group(1)!),style:t.bodyMedium?.copyWith(height:1.45)),
    ]);
  }
  // Drop a language tag on the fence's first line ("```dart").
  static String _stripLang(String block){
    final nl=block.indexOf('\n');
    if(nl<0)return block.trim();
    final first=block.substring(0,nl).trim();
    return (RegExp(r'^[A-Za-z0-9_+-]{0,20}$').hasMatch(first)?block.substring(nl+1):block).trimRight();
  }
}

class _PromptSheet extends StatefulWidget {
  const _PromptSheet({required this.title});
  final String title;
  @override
  State<_PromptSheet> createState()=>_PromptSheetState();
}

class _PromptSheetState extends State<_PromptSheet> {
  final _c=TextEditingController();
  @override
  void initState(){super.initState();_c.addListener(()=>setState((){}));}
  @override
  void dispose(){_c.dispose();super.dispose();}
  @override
  Widget build(BuildContext context){
    final t=Theme.of(context).textTheme;
    return Padding(padding:EdgeInsets.fromLTRB(Gap.xl,0,Gap.xl,Gap.xl+MediaQuery.viewInsetsOf(context).bottom),child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Text(widget.title,style:t.titleLarge),
      const SizedBox(height:Gap.md),
      TextField(controller:_c,autofocus:true,minLines:3,maxLines:8,maxLength:4000,textCapitalization:TextCapitalization.sentences,
        decoration:const InputDecoration(labelText:'Next prompt',alignLabelWithHint:true)),
      const SizedBox(height:Gap.sm),
      FilledButton.icon(onPressed:_c.text.trim().isEmpty?null:()=>Navigator.pop(context,_c.text.trim()),icon:const Icon(Icons.send_rounded),label:const Text('Send')),
    ]));
  }
}

/// A reply shown in a card: Markdown rendered, at most about eight lines
/// until "Show all".
class CollapsedReply extends StatefulWidget {
  const CollapsedReply(this.text,{super.key});
  final String text;
  @override
  State<CollapsedReply> createState()=>_CollapsedReplyState();
}
class _CollapsedReplyState extends State<CollapsedReply>{
  bool _all=false;
  @override
  Widget build(BuildContext context){
    final long=widget.text.length>360||'\n'.allMatches(widget.text).length>7;
    final body=MarkdownLite(widget.text);
    if(!long)return body;
    return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      if(_all) body
      else ShaderMask(
        shaderCallback:(r)=>const LinearGradient(begin:Alignment.topCenter,end:Alignment.bottomCenter,colors:[Colors.white,Colors.white,Colors.transparent],stops:[0,.75,1]).createShader(r),
        blendMode:BlendMode.dstIn,
        child:ConstrainedBox(constraints:const BoxConstraints(maxHeight:180),child:ClipRect(child:SingleChildScrollView(physics:const NeverScrollableScrollPhysics(),child:body)))),
      TextButton(style:TextButton.styleFrom(padding:EdgeInsets.zero,visualDensity:VisualDensity.compact),
        onPressed:()=>setState(()=>_all=!_all),child:Text(_all?'Show less':'Show all')),
    ]);
  }
}
