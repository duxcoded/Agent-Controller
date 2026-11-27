import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/approvals.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import '../../shared/components.dart';
import '../usage/usage.dart' show untilText;

/// One folder's task queue on one PC: state, the tasks in order, and the
/// controls the relay contract allows (add, cancel and reorder waiting tasks,
/// pause and resume). Tasks run one after another in one continuing session.
class QueueCard extends ConsumerStatefulWidget {
  const QueueCard({super.key,required this.device,required this.workspace,this.showDevice=false,this.compact=false});
  final Device device;
  final Workspace workspace;
  final bool showDevice;
  /// An empty, running queue as one row (folder and Add to queue) for a shared list.
  final bool compact;
  @override
  ConsumerState<QueueCard> createState()=>_QueueCardState();
}

class _QueueCardState extends ConsumerState<QueueCard> {
  bool _busy=false;
  bool _allFinished=false;

  Future<void> _send(String type,Future<String> Function(RemoteApi api,RelayConfig cfg) call,{String? ok})async{
    final config=ref.read(configProvider);
    if(config==null)return;
    setState(()=>_busy=true);
    HapticFeedback.selectionClick();
    try{
      final id=await call(ref.read(remoteApiProvider),config);
      ref.read(sentCommandsProvider.notifier).update((m)=>{...m,id:(deviceId:widget.device.id,type:type,managedId:null,sentAt:DateTime.now())});
      ref.invalidate(devicesProvider);
      if(ok!=null&&mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(ok)));
    }on ApprovalFailure catch(e){
      if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.message)));
    }finally{
      if(mounted)setState(()=>_busy=false);
    }
  }

  Future<void> _add()async{
    final text=await showModalBottomSheet<String>(context:context,isScrollControlled:true,showDragHandle:true,useSafeArea:true,
      builder:(_)=>_AddTaskSheet(folder:widget.workspace.name,deviceId:widget.device.id,workspaceId:widget.workspace.id));
    if(text==null||!mounted)return;
    await _send('enqueue',(api,cfg)=>api.enqueue(cfg,deviceId:widget.device.id,workspaceId:widget.workspace.id,prompt:text),ok:'Added to the ${widget.workspace.name} queue.');
  }

  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final q=widget.device.queueFor(widget.workspace.id);
    final tasks=q?.tasks??const <QueueTask>[];
    final queued=q?.queued??const <QueueTask>[];
    final finished=[for(final x in tasks) if(x.state!='queued'&&x.state!='running') x];
    final hiddenFinished=_allFinished?0:(finished.length-3).clamp(0,finished.length);
    final hide={for(final x in finished.take(hiddenFinished)) x.taskId};
    final shown=[for(final x in tasks) if(!hide.contains(x.taskId)) x];
    final running=q?.running;
    final paused=q?.paused==true;
    final (label,tone,live)=paused?('Paused',c.tertiary,false):running!=null?('Running',c.primary,true):queued.isNotEmpty?('Starting',c.primary,false):('Idle',c.onSurfaceVariant,false);
    final resume=paused&&q!.reason=='rate_limited'&&q.resumeAt!=null?q.resumeAt:null;
    if(widget.compact&&tasks.isEmpty&&!paused){
      return Padding(padding:const EdgeInsets.symmetric(vertical:Gap.xs),child:Row(children:[
        Icon(Icons.folder_outlined,size:18,color:c.onSurfaceVariant),const SizedBox(width:Gap.sm),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(widget.workspace.name,style:mono(t.titleSmall),overflow:TextOverflow.ellipsis),
          Text('${widget.showDevice?'${widget.device.name} · ':''}Queue empty',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
        ])),
        TextButton.icon(onPressed:_busy?null:_add,icon:const Icon(Icons.playlist_add_rounded,size:18),label:const Text('Add to queue')),
      ]));
    }
    return Panel(accent:paused?c.tertiary:null,child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Row(children:[
        Icon(Icons.folder_outlined,size:18,color:c.onSurfaceVariant),const SizedBox(width:Gap.sm),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(widget.workspace.name,style:mono(t.titleSmall),overflow:TextOverflow.ellipsis),
          Text('${widget.showDevice?'${widget.device.name} · ':''}${queued.length} waiting',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
        ])),
        StatusPill(label,active:live,live:live,color:tone),
      ]),
      if(paused)...[
        const SizedBox(height:Gap.md),
        Container(padding:const EdgeInsets.all(Gap.md),
          decoration:BoxDecoration(color:c.tertiary.withValues(alpha:.08),borderRadius:BorderRadius.circular(10),border:Border.all(color:c.tertiary.withValues(alpha:.25))),
          child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text(q!.pauseText!,style:t.bodyMedium?.copyWith(color:c.tertiary,fontWeight:FontWeight.w600)),
            if(resume!=null) Text('Resumes at ${clockTime(resume)}, ${untilText(resume)}.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))
            else Text('Waiting tasks stay queued until you resume.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
          ])),
      ],
      const SizedBox(height:Gap.sm),
      if(tasks.isEmpty)
        Padding(padding:const EdgeInsets.symmetric(vertical:Gap.sm),child:Text('Queue empty. Tasks you add run one after another.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)))
      else ...[
        // Finished tasks pile up: keep the last three, the rest on request.
        if(!_allFinished&&hiddenFinished>0)
          Align(alignment:Alignment.centerLeft,child:TextButton(style:TextButton.styleFrom(visualDensity:VisualDensity.compact),
            onPressed:()=>setState(()=>_allFinished=true),child:Text('Show $hiddenFinished earlier')),),
        for(final (i,task) in shown.indexed) _TaskRow(
          task:task,last:i==shown.length-1,
          queuedIndex:queued.indexWhere((x)=>x.taskId==task.taskId),queuedCount:queued.length,busy:_busy,
          onUp:(qi)=>_send('move',(api,cfg)=>api.move(cfg,deviceId:widget.device.id,taskId:task.taskId,position:qi-1)),
          onDown:(qi)=>_send('move',(api,cfg)=>api.move(cfg,deviceId:widget.device.id,taskId:task.taskId,position:qi+1)),
          onCancel:()=>_send('cancel',(api,cfg)=>api.cancel(cfg,deviceId:widget.device.id,taskId:task.taskId),ok:'Task removed from the queue.'),
        ),
      ],
      const SizedBox(height:Gap.sm),
      Row(children:[
        Expanded(child:FilledButton.tonalIcon(onPressed:_busy?null:_add,icon:const Icon(Icons.playlist_add_rounded),label:const Text('Add to queue'))),
        const SizedBox(width:Gap.sm),
        if(paused) Expanded(child:OutlinedButton.icon(onPressed:_busy?null:()=>_send('resume',(api,cfg)=>api.resume(cfg,deviceId:widget.device.id,workspaceId:widget.workspace.id)),
          icon:const Icon(Icons.play_arrow_rounded),label:const Text('Resume')))
        // Also when idle: pause first, line tasks up, reorder, then resume.
        else Expanded(child:OutlinedButton.icon(onPressed:_busy?null:()=>_send('pause',(api,cfg)=>api.pause(cfg,deviceId:widget.device.id,workspaceId:widget.workspace.id)),
          icon:const Icon(Icons.pause_rounded),label:const Text('Pause'))),
      ]),
    ]));
  }
}

class _TaskRow extends StatelessWidget {
  const _TaskRow({required this.task,required this.queuedIndex,required this.queuedCount,required this.busy,required this.onUp,required this.onDown,required this.onCancel,this.last=false});
  final QueueTask task;
  final int queuedIndex,queuedCount;
  final bool busy,last;
  final ValueChanged<int> onUp,onDown;
  final VoidCallback onCancel;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final queued=task.state=='queued';
    final finished=const {'done','cancelled'}.contains(task.state);
    final tone=switch(task.state){'running'=>c.primary,'failed'=>c.error,'interrupted'=>c.tertiary,_=>c.onSurfaceVariant};
    return DecoratedBox(
      decoration:BoxDecoration(border:last?null:Border(bottom:BorderSide(color:c.outlineVariant))),
      child:Padding(padding:const EdgeInsets.symmetric(vertical:Gap.sm),child:Opacity(opacity:finished ? 0.6 : 1,child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
        SizedBox(width:26,child:Padding(padding:const EdgeInsets.only(top:2),child:Text(queued?'${queuedIndex+1}'.padLeft(2,'0'):'·',style:mono(t.labelMedium)?.copyWith(color:c.onSurfaceVariant)))),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(task.preview.isEmpty?'(no preview)':task.preview,maxLines:3,overflow:TextOverflow.ellipsis,
            style:t.bodyMedium?.copyWith(color:task.preview.isEmpty?c.onSurfaceVariant:c.onSurface,decoration:task.state=='cancelled'?TextDecoration.lineThrough:null)),
          const SizedBox(height:2),
          Row(children:[
            if(task.state=='running')...[LiveDot(color:tone,size:7),const SizedBox(width:6)] else ...[StatusDot(color:tone,size:7),const SizedBox(width:6)],
            Text('${task.label} · ${clockTime(task.updatedAt)}',style:t.bodySmall?.copyWith(color:tone==c.onSurfaceVariant?c.onSurfaceVariant:tone)),
          ]),
        ])),
        if(queued)...[
          IconButton(tooltip:'Move up',visualDensity:VisualDensity.compact,onPressed:busy||queuedIndex<=0?null:()=>onUp(queuedIndex),icon:const Icon(Icons.arrow_upward_rounded,size:18)),
          IconButton(tooltip:'Move down',visualDensity:VisualDensity.compact,onPressed:busy||queuedIndex>=queuedCount-1?null:()=>onDown(queuedIndex),icon:const Icon(Icons.arrow_downward_rounded,size:18)),
          IconButton(tooltip:'Remove from queue',visualDensity:VisualDensity.compact,onPressed:busy?null:onCancel,icon:Icon(Icons.close_rounded,size:18,color:c.error)),
        ],
      ]))));
  }
}

/// Unsent queue prompts by PC and folder, kept while the sheet is closed.
final queueDraftProvider=StateProvider<Map<String,String>>((_)=>const {});

class _AddTaskSheet extends ConsumerStatefulWidget {
  const _AddTaskSheet({required this.folder,required this.deviceId,required this.workspaceId});
  final String folder,deviceId,workspaceId;
  @override
  ConsumerState<_AddTaskSheet> createState()=>_AddTaskSheetState();
}

class _AddTaskSheetState extends ConsumerState<_AddTaskSheet> {
  final _c=TextEditingController();
  String get _key=>'${widget.deviceId}/${widget.workspaceId}';
  @override
  void initState(){
    super.initState();
    _c.text=ref.read(queueDraftProvider)[_key]??'';
    _c.addListener((){
      setState((){});
      final text=_c.text;
      Future.microtask((){if(mounted)ref.read(queueDraftProvider.notifier).update((m)=>{...m,_key:text});});
    });
  }
  @override
  void dispose(){_c.dispose();super.dispose();}
  @override
  Widget build(BuildContext context){
    final t=Theme.of(context).textTheme;
    final c=Theme.of(context).colorScheme;
    return Padding(padding:EdgeInsets.fromLTRB(Gap.xl,0,Gap.xl,Gap.xl+MediaQuery.viewInsetsOf(context).bottom),child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Text('Add to ${widget.folder} queue',style:t.titleLarge),
      const SizedBox(height:Gap.xs),
      Text('Runs after the tasks before it, in the same Claude Code session.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
      const SizedBox(height:Gap.md),
      TextField(controller:_c,autofocus:true,minLines:3,maxLines:8,maxLength:4000,textCapitalization:TextCapitalization.sentences,
        decoration:const InputDecoration(labelText:'Task for Claude',alignLabelWithHint:true)),
      const SizedBox(height:Gap.sm),
      FilledButton.icon(onPressed:_c.text.trim().isEmpty?null:(){
        final text=_c.text.trim();
        ref.read(queueDraftProvider.notifier).update((m)=>{...m}..remove(_key));
        Navigator.pop(context,text);
      },icon:const Icon(Icons.playlist_add_rounded),label:const Text('Add to queue')),
    ]));
  }
}
