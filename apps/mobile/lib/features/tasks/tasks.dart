import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/approvals.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import '../remote/remote_widgets.dart';
import '../remote/queue_widgets.dart';
import '../../shared/components.dart';
import 'preview_queue.dart';

class TasksPage extends ConsumerWidget {
  const TasksPage({super.key});
  Future<void> _newTask(BuildContext context,WidgetRef ref) async {
    final task=await showModalBottomSheet<(String,String,String)>(
      context:context,showDragHandle:true,isScrollControlled:true,useSafeArea:true,builder:(_)=>const _TaskEditor(),
    );
    if(task!=null&&context.mounted&&ref.read(previewProvider)){
      HapticFeedback.lightImpact();
      ref.read(previewQueueProvider.notifier).add(task.$1,task.$2,task.$3);
    }
  }
  @override
  Widget build(BuildContext context,WidgetRef ref) {
    final preview=ref.watch(previewProvider);
    return PageFrame(title:'Started from this phone',subtitle:'',
      actions:preview?[IconButton(tooltip:'Add sample task',onPressed:()=>_newTask(context,ref),icon:const Icon(Icons.add_rounded))]:null,
      children:[const _RemoteTasks(),if(preview)...[const SectionLabel('Design preview'),_PreviewQueue(onAdd:()=>_newTask(context,ref))]]);
  }
}

/// Claude Code sessions started from this phone, across PCs, with a way to
/// start a new one. Only PCs with Remote control on accept work.
class _RemoteTasks extends ConsumerWidget {
  const _RemoteTasks();
  Future<void> _newTask(BuildContext context,List<Device> pcs)async{
    await showModalBottomSheet<void>(context:context,isScrollControlled:true,showDragHandle:true,useSafeArea:true,
      builder:(_)=>_NewTaskSheet(pcs:pcs));
  }
  /// Queues with work or a pause get a full card; empty ones share one
  /// compact list so they don't push everything else off screen.
  List<Widget> _queues(List<Device> enabled){
    final busy=<Widget>[];
    final empty=<(Device,Workspace)>[];
    for(final d in enabled){
      for(final w in d.workspaces){
        final q=d.queueFor(w.id);
        if((q?.tasks.isNotEmpty??false)||q?.paused==true){busy.add(QueueCard(key:ValueKey('${d.id}/${w.id}'),device:d,workspace:w,showDevice:enabled.length>1));}
        else{empty.add((d,w));}
      }
    }
    if(busy.isEmpty&&empty.isEmpty)return const [];
    return [
      const SectionLabel('Queues'),
      ...busy,
      if(empty.isNotEmpty) Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.md,vertical:Gap.xs),child:Column(children:[
        for(final (i,(d,w)) in empty.indexed)...[
          if(i>0) const Divider(height:1),
          QueueCard(key:ValueKey('${d.id}/${w.id}'),device:d,workspace:w,showDevice:enabled.length>1,compact:true),
        ],
      ])),
    ];
  }

  @override
  Widget build(BuildContext context,WidgetRef ref){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final config=ref.watch(configProvider);
    final result=ref.watch(devicesProvider);
    if(config==null){
      return EmptyPanel(icon:Icons.link_off_rounded,title:'This phone is not paired',message:'Pair with your relay to run Claude Code or Codex on your PC from here.',
        action:FilledButton(onPressed:()=>context.push('/settings'),child:const Text('Pair this phone')));
    }
    if(result.isLoading&&!result.hasValue)return const Center(child:Padding(padding:EdgeInsets.all(Gap.xl),child:CircularProgressIndicator()));
    if(result.hasError)return EmptyPanel(icon:Icons.cloud_off_rounded,title:'Unable to load tasks',message:'Check your relay connection.',action:OutlinedButton(onPressed:()=>ref.invalidate(devicesProvider),child:const Text('Retry')));
    final devices=result.valueOrNull??const <Device>[];
    final enabled=devices.where((d)=>d.remoteControl).toList();
    final ready=enabled.where((d)=>d.online&&d.workspaces.isNotEmpty).toList();
    final sessions=ref.watch(managedSessionsProvider);
    final active=sessions.where((r)=>r.$2.canStop).length;
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      EnterStagger(index:0,child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Text(sessions.isEmpty?'Run Claude Code from here':active>0?'$active task${active==1?'':'s'} running':'No task running',style:t.headlineSmall),
        const SizedBox(height:Gap.xs),
        Text('Start Claude Code or Codex in a folder your PC allows, then follow, continue or stop it.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
        const SizedBox(height:Gap.lg),
      ])),
      if(enabled.isEmpty)
        Panel(child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Icon(Icons.power_settings_new_rounded,size:20,color:c.onSurfaceVariant),
          const SizedBox(width:Gap.md),
          Expanded(child:Text(devices.isEmpty
              ?'No PC is registered yet. Install Pygg Sync on a PC first.'
              :'Remote control is off on ${devices.length==1?devices.first.name:'every PC'}. Turn it on in Pygg Sync on the PC and add the folders Claude may work in.',
            style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))),
        ]))
      else ...[
        FilledButton.icon(onPressed:ready.isEmpty?null:()=>_newTask(context,ready),icon:const Icon(Icons.play_arrow_rounded),label:const Text('Run a task now')),
        if(ready.isEmpty) Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Text(
          enabled.every((d)=>!d.online)?'The PC with Remote control is offline.':'Add a folder under Remote control in Pygg Sync on the PC.',
          style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
        const SizedBox(height:Gap.sm),
        for(final d in enabled) CommandStatusList(device:d),
        if(sessions.isNotEmpty) SectionLabel('Started from this phone · ${sessions.length}'),
        for(final (i,(d,m)) in sessions.indexed) EnterStagger(index:i+1,child:ManagedSessionCard(key:ValueKey(m.managedId),device:d,session:m,showDevice:devices.length>1)),
        ..._queues(enabled),
        if(sessions.isEmpty) const EmptyPanel(icon:Icons.playlist_add_rounded,title:'Nothing started from this phone yet',message:'Run a task now starts its own Claude Code session. Add to queue lines tasks up in a folder and runs them one after another.'),
      ],
      Padding(padding:const EdgeInsets.only(top:Gap.md,bottom:Gap.xl),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Icon(Icons.lock_outline_rounded,size:16,color:c.onSurfaceVariant),const SizedBox(width:Gap.sm),
        Expanded(child:Text('Claude runs on the PC with your usual permission rules, only in folders allowed there. Prompts and Claude\'s last reply pass through your relay. Sessions started in a terminal stay view-only.',
          style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
      ])),
    ]);
  }
}

class _NewTaskSheet extends StatefulWidget {
  const _NewTaskSheet({required this.pcs});
  final List<Device> pcs;
  @override
  State<_NewTaskSheet> createState()=>_NewTaskSheetState();
}

class _NewTaskSheetState extends State<_NewTaskSheet> {
  late Device pc=widget.pcs.first;
  @override
  Widget build(BuildContext context){
    final t=Theme.of(context).textTheme;
    return SingleChildScrollView(padding:EdgeInsets.fromLTRB(Gap.xl,0,Gap.xl,Gap.xl+MediaQuery.viewInsetsOf(context).bottom),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Text('Run a task now',style:t.titleLarge),
      const SizedBox(height:Gap.md),
      if(widget.pcs.length>1)...[
        Wrap(spacing:Gap.sm,children:[for(final d in widget.pcs) ChoiceChip(label:Text(d.name),selected:pc.id==d.id,onSelected:(_)=>setState(()=>pc=d))]),
        const SizedBox(height:Gap.md),
      ],
      RunForm(key:ValueKey(pc.id),device:pc,onSent:()=>Navigator.of(context).maybePop()),
    ]));
  }
}

/// Labelled, local-only sample of the planned queue (design preview).
class _PreviewQueue extends ConsumerWidget {
  const _PreviewQueue({required this.onAdd});
  final VoidCallback onAdd;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final queue=ref.watch(previewQueueProvider);
    final controller=ref.read(previewQueueProvider.notifier);
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      const PreviewNotice(),
      const SizedBox(height:Gap.md),
      Row(crossAxisAlignment:CrossAxisAlignment.baseline,textBaseline:TextBaseline.alphabetic,children:[
        RollingNumber('${queue.tasks.length}',style:mono(t.headlineMedium)?.copyWith(fontWeight:FontWeight.w500)),
        const SizedBox(width:Gap.sm),
        Expanded(child:Text('sample task${queue.tasks.length==1?'':'s'} queued',style:t.titleMedium)),
        StatusPill(queue.paused?'Paused':'Ready',active:!queue.paused,color:queue.paused?c.tertiary:null),
      ]),
      const SizedBox(height:Gap.md),
      Row(children:[
        Expanded(child:FilledButton.icon(onPressed:onAdd,icon:const Icon(Icons.add_rounded),label:const Text('Add task'))),
        const SizedBox(width:Gap.sm),
        Expanded(child:OutlinedButton.icon(onPressed:(){HapticFeedback.selectionClick();controller.togglePause();},
          icon:Icon(queue.paused?Icons.play_arrow_rounded:Icons.pause_rounded),label:Text(queue.paused?'Resume':'Pause'))),
      ]),
      const SectionLabel('In progress · example'),
      Panel(child:Row(children:[
        LiveDot(color:c.primary),const SizedBox(width:Gap.md),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text('Implement authentication',style:t.titleSmall),
          Text('Claude Code · Studio API',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
        ])),
        const StatusPill('Sample',active:false),
      ])),
      SectionLabel('Up next · ${queue.tasks.length}',action:'Reset',onAction:controller.reset),
      if(queue.tasks.isEmpty) const EmptyPanel(icon:Icons.playlist_add,title:'Queue is empty',message:'Add a sample task to explore the flow.')
      else Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.md,vertical:Gap.xs),child:Column(children:[
        for(final (index,task) in queue.tasks.indexed) DecoratedBox(
          decoration:BoxDecoration(border:index==queue.tasks.length-1?null:Border(bottom:BorderSide(color:c.outlineVariant))),
          child:Padding(padding:const EdgeInsets.symmetric(vertical:Gap.sm),child:Row(children:[
            SizedBox(width:28,child:Text('${index+1}'.padLeft(2,'0'),style:mono(t.labelMedium)?.copyWith(color:c.onSurfaceVariant))),
            const SizedBox(width:Gap.sm),
            Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
              Text(task.title,style:t.bodyMedium?.copyWith(fontWeight:FontWeight.w600),maxLines:2,overflow:TextOverflow.ellipsis),
              Text('${task.provider} · ${task.project}${queue.paused?' · paused':''}',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
            ])),
            PopupMenuButton<String>(
              tooltip:'Sample task actions',icon:const Icon(Icons.more_vert_rounded,size:20),
              onSelected:(action){HapticFeedback.selectionClick();switch(action){case 'up':controller.move(task.id,-1);break;case 'down':controller.move(task.id,1);break;case 'remove':controller.remove(task.id);break;}},
              itemBuilder:(_)=>[
                PopupMenuItem(value:'up',enabled:index>0,child:const Text('Move up')),
                PopupMenuItem(value:'down',enabled:index<queue.tasks.length-1,child:const Text('Move down')),
                const PopupMenuItem(value:'remove',child:Text('Remove sample task')),
              ]),
          ]))),
      ])),
      Padding(padding:const EdgeInsets.only(top:Gap.sm,bottom:Gap.xl),child:Text('Local preview only. Nothing executes or leaves this app.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
    ]);
  }
}

class _TaskEditor extends StatefulWidget {
  const _TaskEditor();
  @override
  State<_TaskEditor> createState()=>_TaskEditorState();
}
class _TaskEditorState extends State<_TaskEditor> {
  final form=GlobalKey<FormState>();
  final title=TextEditingController(),project=TextEditingController(text:'Studio API');
  String provider='Claude Code';
  @override
  void dispose(){title.dispose();project.dispose();super.dispose();}
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return SafeArea(child:SingleChildScrollView(
      padding:EdgeInsets.fromLTRB(Gap.xl,Gap.sm,Gap.xl,Gap.xl+MediaQuery.viewInsetsOf(context).bottom),
      child:Form(key:form,child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Text('New sample task',style:t.titleLarge),
        const SizedBox(height:Gap.xs),
        Text('Stays in the preview queue on this phone.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
        const SizedBox(height:Gap.lg),
        TextFormField(controller:title,maxLength:160,autofocus:true,decoration:const InputDecoration(labelText:'Task title'),validator:(v)=>v==null||v.trim().isEmpty?'Enter a title':null),
        const SizedBox(height:Gap.sm),
        TextFormField(controller:project,maxLength:80,decoration:const InputDecoration(labelText:'Project'),validator:(v)=>v==null||v.trim().isEmpty?'Enter a project':null),
        const SizedBox(height:Gap.sm),
        SegmentedButton<String>(showSelectedIcon:false,segments:const [ButtonSegment(value:'Claude Code',label:Text('Claude Code')),ButtonSegment(value:'Codex',label:Text('Codex'))],
          selected:{provider},onSelectionChanged:(s)=>setState(()=>provider=s.first)),
        const SizedBox(height:Gap.lg),
        FilledButton(onPressed:(){if(form.currentState!.validate())Navigator.pop(context,(title.text,provider,project.text));},child:const Text('Add to preview queue')),
      ])),
    ));
  }
}
