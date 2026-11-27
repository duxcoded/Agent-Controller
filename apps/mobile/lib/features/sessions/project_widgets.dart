import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/approvals.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import '../../shared/components.dart';
import 'observed_session_card.dart';
import 'observed_sessions.dart';

/// `3m ago`, `2h ago`, `just now`.
String agoText(DateTime t,{DateTime? now}){
  final d=(now??DateTime.now()).difference(t);
  if(d.isNegative||d.inSeconds<60)return 'just now';
  if(d.inMinutes<60)return '${d.inMinutes}m ago';
  if(d.inHours<48)return '${d.inHours}h ago';
  return '${d.inDays}d ago';
}

/// Last test/build result: "✓ 57 passed · cargo · 3m ago".
class CheckChip extends StatelessWidget {
  const CheckChip({super.key,required this.check});
  final CheckResult check;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final tone=check.ok?c.primary:c.error;
    return Container(padding:const EdgeInsets.symmetric(horizontal:Gap.sm,vertical:Gap.xs),
      decoration:BoxDecoration(color:tone.withValues(alpha:.10),borderRadius:BorderRadius.circular(6),border:Border.all(color:tone.withValues(alpha:.35))),
      child:Row(mainAxisSize:MainAxisSize.min,children:[
        Icon(check.ok?Icons.check_rounded:Icons.close_rounded,size:14,color:tone),const SizedBox(width:4),
        Flexible(child:Text('${check.summary} · ${check.tool} · ${agoText(check.at)}',overflow:TextOverflow.ellipsis,
          style:mono(Theme.of(context).textTheme.labelSmall)?.copyWith(color:tone,fontWeight:FontWeight.w600))),
      ]));
  }
}

/// Branch, ahead/behind, change count and +/- totals for one project.
class ProjectStats extends StatelessWidget {
  const ProjectStats({super.key,required this.project});
  final Project project;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final p=project;
    final muted=t.bodySmall?.copyWith(color:c.onSurfaceVariant);
    return Wrap(spacing:Gap.md,runSpacing:Gap.xs,crossAxisAlignment:WrapCrossAlignment.center,children:[
      if(p.isGit) Row(mainAxisSize:MainAxisSize.min,children:[
        Icon(Icons.call_split_rounded,size:14,color:c.onSurfaceVariant),const SizedBox(width:4),
        ConstrainedBox(constraints:const BoxConstraints(maxWidth:180),child:Text(p.branch!,style:mono(t.bodySmall),overflow:TextOverflow.ellipsis)),
      ])
      else Text('Not a git repository',style:muted),
      if((p.ahead??0)>0) Text('↑${p.ahead}',style:mono(t.bodySmall)?.copyWith(color:c.onSurface)),
      if((p.behind??0)>0) Text('↓${p.behind}',style:mono(t.bodySmall)?.copyWith(color:c.tertiary)),
      if(p.isGit) Text(p.changedCount==0?'No changes':'${p.changedCount} file${p.changedCount==1?'':'s'} changed',style:muted),
      if(p.added>0) Text('+${p.added}',style:mono(t.bodySmall)?.copyWith(color:c.primary)),
      if(p.deleted>0) Text('−${p.deleted}',style:mono(t.bodySmall)?.copyWith(color:c.error)),
    ]);
  }
}

/// Project header card in the Sessions list; opens the project screen.
class ProjectCard extends StatelessWidget {
  const ProjectCard({super.key,required this.device,required this.project,this.showDevice=false,this.sameChangesAs});
  final Device device;
  final Project project;
  final bool showDevice;
  /// Name of an earlier project in the same repo that reported exactly these changes.
  final String? sameChangesAs;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final failed=project.lastCheck?.ok==false;
    return Panel(padding:EdgeInsets.zero,accent:failed?c.error:null,child:InkWell(
      onTap:()=>Navigator.of(context,rootNavigator:true).push(MaterialPageRoute<void>(builder:(_)=>ProjectPage(deviceId:device.id,projectId:project.projectId))),
      child:Padding(padding:const EdgeInsets.all(Gap.lg),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Row(children:[
          Expanded(child:Text(project.name,style:t.titleMedium,overflow:TextOverflow.ellipsis)),
          if(showDevice) Text(device.name,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
          Icon(Icons.chevron_right_rounded,color:c.onSurfaceVariant),
        ]),
        const SizedBox(height:Gap.xs),
        if(sameChangesAs!=null) Text('Same repo changes as $sameChangesAs',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))
        else ProjectStats(project:project),
        if(project.lastCheck!=null)...[const SizedBox(height:Gap.sm),CheckChip(check:project.lastCheck!)],
        ...(){
          final mine=device.sessions.where((x)=>x.project==project.name&&x.observed);
          final needs=mine.where((x)=>x.waiting).length,running=mine.where((x)=>x.status=='running').length;
          if(needs==0&&running==0)return const <Widget>[];
          return [const SizedBox(height:Gap.sm),Wrap(spacing:Gap.md,children:[
            if(needs>0) StatusPill('$needs need${needs==1?'s':''} you',active:false,color:c.tertiary),
            if(running>0) StatusPill('$running running',active:true),
          ])];
        }(),
      ]))));
  }
}

/// One project: its changed files (tap for the diff) and its sessions.
class ProjectPage extends ConsumerWidget {
  const ProjectPage({super.key,required this.deviceId,required this.projectId});
  final String deviceId,projectId;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final config=ref.watch(configProvider);
    final result=ref.watch(devicesProvider);
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    Device? device;
    for(final d in result.valueOrNull??const <Device>[]){if(d.id==deviceId){device=d;break;}}
    final project=device?.projectById(projectId);
    final d=device;
    return PageFrame(title:project?.name??'Project',subtitle:'',
      onRefresh:()async{if(config!=null){try{ref.invalidate(devicesProvider);await ref.read(devicesProvider.future);}catch(_){}}},
      children:[
        if(result.isLoading&&!result.hasValue)const Center(child:Padding(padding:EdgeInsets.all(Gap.xl),child:CircularProgressIndicator())),
        if((project==null||d==null)&&!(result.isLoading&&!result.hasValue))
          const EmptyPanel(icon:Icons.folder_off_outlined,title:'Project unavailable',message:'The PC no longer reports this project.'),
        if(project!=null&&d!=null)...[
          Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text('${d.name} · updated ${clockTime(project.updatedAt)}',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
            const SizedBox(height:Gap.sm),
            ProjectStats(project:project),
            if(project.lastCheck!=null)...[const SizedBox(height:Gap.sm),CheckChip(check:project.lastCheck!)],
          ])),
          if(project.isGit)...[
            SectionLabel('Changed files · ${project.changedCount}'),
            if(project.files.isEmpty) Text('Working tree is clean.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))
            else Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.md,vertical:Gap.xs),child:Column(children:[
              for(final (i,f) in project.files.indexed) _FileRow(device:d,project:project,file:f,last:i==project.files.length-1),
            ])),
            if(project.moreFiles>0) Padding(padding:const EdgeInsets.only(bottom:Gap.md),child:Text('and ${project.moreFiles} more file${project.moreFiles==1?'':'s'} not listed',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
          ],
          SectionLabel('Sessions'),
          ...(){
            final rows=observedRows([d]).where((r)=>r.$2.project==project.name).toList();
            if(rows.isEmpty)return [Text('No session reported in this project.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))];
            return [for(final r in rows) ObservedSessionCard(device:d,session:r.$2)];
          }(),
          Padding(padding:const EdgeInsets.only(top:Gap.md,bottom:Gap.xl),child:Text('Diffs are fetched from the PC when you open a file, pass through your relay with secrets masked, and expire after 10 minutes.',
            style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
        ],
      ]);
  }
}

class _FileRow extends StatelessWidget {
  const _FileRow({required this.device,required this.project,required this.file,this.last=false});
  final Device device;
  final Project project;
  final ChangedFile file;
  final bool last;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final tone=switch(file.status){'A'=>c.primary,'D'=>c.error,'?'=>c.onSurfaceVariant,_=>c.tertiary};
    final slash=file.path.lastIndexOf('/');
    final dir=slash<0?'':file.path.substring(0,slash+1),name=file.path.substring(slash+1);
    return InkWell(
      onTap:()=>Navigator.of(context,rootNavigator:true).push(MaterialPageRoute<void>(builder:(_)=>DiffPage(deviceId:device.id,projectId:project.projectId,file:file.path))),
      child:DecoratedBox(decoration:BoxDecoration(border:last?null:Border(bottom:BorderSide(color:c.outlineVariant))),
        child:Padding(padding:const EdgeInsets.symmetric(vertical:Gap.md),child:Row(children:[
          Semantics(label:file.statusLabel,child:Container(width:22,height:22,alignment:Alignment.center,
            decoration:BoxDecoration(color:tone.withValues(alpha:.12),borderRadius:BorderRadius.circular(5)),
            child:Text(file.status,style:mono(t.labelSmall)?.copyWith(color:tone,fontWeight:FontWeight.w700)))),
          const SizedBox(width:Gap.md),
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text(name,style:mono(t.bodyMedium),overflow:TextOverflow.ellipsis),
            if(dir.isNotEmpty) Text(dir,style:mono(t.labelSmall)?.copyWith(color:c.onSurfaceVariant),overflow:TextOverflow.ellipsis),
          ])),
          const SizedBox(width:Gap.sm),
          if(file.binary) Text(file.status=='?'?'new':file.status=='D'?'deleted':'binary',style:t.labelSmall?.copyWith(color:c.onSurfaceVariant))
          else ...[
            Text('+${file.added??0}',style:mono(t.labelMedium)?.copyWith(color:c.primary)),
            const SizedBox(width:Gap.sm),
            Text('−${file.deleted??0}',style:mono(t.labelMedium)?.copyWith(color:c.error)),
          ],
          Icon(Icons.chevron_right_rounded,size:18,color:c.onSurfaceVariant),
        ]))));
  }
}

/// Asks the PC for one file's diff, polls until it arrives, and shows it.
class DiffPage extends ConsumerStatefulWidget {
  const DiffPage({super.key,required this.deviceId,required this.projectId,required this.file,this.pollEvery=const Duration(milliseconds:1500),this.giveUpAfter=const Duration(seconds:30)});
  final String deviceId,projectId,file;
  final Duration pollEvery,giveUpAfter;
  @override
  ConsumerState<DiffPage> createState()=>_DiffPageState();
}

class _DiffPageState extends ConsumerState<DiffPage> {
  DiffResult? _diff;
  String? _error;
  Timer? _timer;
  @override
  void initState(){super.initState();WidgetsBinding.instance.addPostFrameCallback((_)=>_load());}
  @override
  void dispose(){_timer?.cancel();super.dispose();}

  Future<void> _load()async{
    _timer?.cancel();
    setState((){_diff=null;_error=null;});
    final config=ref.read(configProvider);
    if(config==null){setState(()=>_error='Connect to your relay first.');return;}
    final api=ref.read(remoteApiProvider);
    try{
      final id=await api.diff(config,deviceId:widget.deviceId,projectId:widget.projectId,file:widget.file);
      final deadline=DateTime.now().add(widget.giveUpAfter);
      var inFlight=false;
      _timer=Timer.periodic(widget.pollEvery,(timer)async{
        if(inFlight)return;
        if(DateTime.now().isAfter(deadline)){timer.cancel();if(mounted)setState(()=>_error='The PC did not send the diff. It may be offline.');return;}
        inFlight=true;
        try{
          final d=await api.fetchDiff(config,id,deviceId:widget.deviceId);
          if(d!=null){timer.cancel();if(mounted)setState(()=>_diff=d);}
        }on ApprovalFailure catch(e){timer.cancel();if(mounted)setState(()=>_error=e.message);}
        finally{inFlight=false;}
      });
    }on ApprovalFailure catch(e){
      if(mounted)setState(()=>_error=e.message);
    }
  }

  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final name=widget.file.split('/').last;
    return Scaffold(
      appBar:AppBar(title:Text(name,style:mono(t.titleMedium)),actions:[
        if(_diff!=null) IconButton(tooltip:'Copy diff',icon:const Icon(Icons.copy_rounded),onPressed:(){
          Clipboard.setData(ClipboardData(text:_diff!.text));
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Diff copied')));
        }),
        IconButton(tooltip:'Reload',icon:const Icon(Icons.refresh_rounded),onPressed:_load),
      ]),
      body:SafeArea(child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Padding(padding:const EdgeInsets.fromLTRB(Gap.lg,0,Gap.lg,Gap.sm),child:Text(widget.file,style:mono(t.bodySmall)?.copyWith(color:c.onSurfaceVariant))),
        const Divider(),
        Expanded(child:_error!=null
          ?Padding(padding:const EdgeInsets.all(Gap.lg),child:EmptyPanel(icon:Icons.error_outline_rounded,title:'Diff unavailable',message:_error!,action:OutlinedButton(onPressed:_load,child:const Text('Try again'))))
          :_diff==null
            ?Center(child:Column(mainAxisSize:MainAxisSize.min,children:[const CircularProgressIndicator(),const SizedBox(height:Gap.md),Text('Asking the PC for this diff…',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))]))
            :DiffView(text:_diff!.text,truncated:_diff!.truncated)),
      ])));
  }
}

/// Unified diff: + green, − red, @@ hunks muted; scrolls both ways.
class DiffView extends StatelessWidget {
  const DiffView({super.key,required this.text,this.truncated=false});
  final String text;
  final bool truncated;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final base=mono(Theme.of(context).textTheme.bodySmall)?.copyWith(height:1.45,fontSize:12.5);
    final lines=text.isEmpty?const <String>[]:text.split('\n');
    Widget line(String l){
      final (Color? bg,Color fg)=
        l.startsWith('+++')||l.startsWith('---')||l.startsWith('diff ')||l.startsWith('index ')?(null,c.onSurfaceVariant)
        :l.startsWith('@@')?(c.secondary.withValues(alpha:.10),c.secondary)
        :l.startsWith('+')?(c.primary.withValues(alpha:.12),c.primary)
        :l.startsWith('-')?(c.error.withValues(alpha:.12),c.error)
        :(null,c.onSurface);
      return Container(color:bg,padding:const EdgeInsets.symmetric(horizontal:Gap.md),child:Text(l.isEmpty?' ':l,style:base?.copyWith(color:fg),softWrap:false));
    }
    return Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      if(truncated) Container(padding:const EdgeInsets.all(Gap.sm),color:c.tertiary.withValues(alpha:.10),
        child:Text('Diff truncated: only the first 20 KB is shown.',style:Theme.of(context).textTheme.bodySmall?.copyWith(color:c.tertiary))),
      if(lines.isEmpty) Padding(padding:const EdgeInsets.all(Gap.lg),child:Text('No text diff available for this file.',style:Theme.of(context).textTheme.bodyMedium?.copyWith(color:c.onSurfaceVariant)))
      else Expanded(child:Scrollbar(child:SingleChildScrollView(child:SingleChildScrollView(scrollDirection:Axis.horizontal,
        child:Padding(padding:const EdgeInsets.symmetric(vertical:Gap.sm),child:IntrinsicWidth(child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[for(final l in lines) line(l)]))))))),
    ]);
  }
}
