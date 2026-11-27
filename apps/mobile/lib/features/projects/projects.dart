import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/state.dart';
import '../../core/models.dart';
import '../../shared/components.dart';
import '../sessions/project_widgets.dart';
import '../sessions/session_card.dart';
import '../sessions/preview_interactions.dart';
import '../tasks/preview_queue.dart';

class ProjectsPage extends ConsumerStatefulWidget {
  const ProjectsPage({super.key});
  @override
  ConsumerState<ProjectsPage> createState()=>_ProjectsPageState();
}
class _ProjectsPageState extends ConsumerState<ProjectsPage>{
  String query='';
  @override
  Widget build(BuildContext context){
    final preview=ref.watch(previewProvider);
    final interactions=ref.watch(previewInteractionsProvider);
    final tasks=ref.watch(previewQueueProvider).tasks;
    final names={...previewSessions.map((s)=>s.project),...tasks.map((t)=>t.project)}.where((p)=>p.toLowerCase().contains(query.trim().toLowerCase())).toList()..sort();
    final config=ref.watch(configProvider);
    final result=ref.watch(devicesProvider);
    final devices=config==null||result.hasError?const <Device>[]:(result.valueOrNull??const <Device>[]);
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final withProjects=devices.where((d)=>d.projects.isNotEmpty).toList();
    return PageFrame(title:'Projects',subtitle:'',
      onRefresh:()async{if(config!=null){try{ref.invalidate(devicesProvider);await ref.read(devicesProvider.future);}catch(_){}}},
      children:[
      if(config!=null&&result.isLoading&&!result.hasValue) const Center(child:Padding(padding:EdgeInsets.all(Gap.xl),child:CircularProgressIndicator())),
      if(config!=null&&result.hasError) EmptyPanel(mascot:MascotPose.error,icon:Icons.cloud_off,title:'Unable to load projects',message:'Check your relay connection.',action:OutlinedButton(onPressed:()=>ref.invalidate(devicesProvider),child:const Text('Retry'))),
      if(config==null) const EmptyPanel(mascot:MascotPose.mobile,icon:Icons.folder_outlined,title:'No projects yet',message:'Pair this phone to see the folders your agents work in.'),
      if(config!=null&&result.hasValue&&withProjects.isEmpty) const EmptyPanel(mascot:MascotPose.waiting,icon:Icons.folder_outlined,title:'No projects reported',message:'A project appears once an agent works in a folder on a PC with Pygg Sync.'),
      for(final d in withProjects)...[
        Padding(padding:const EdgeInsets.fromLTRB(2,Gap.md,2,Gap.sm),child:Row(children:[
          StatusDot(color:d.online?c.primary:c.onSurfaceVariant,size:7),const SizedBox(width:Gap.sm),
          Text('${d.name} · ${d.online?'Online':'Offline'}'.toUpperCase(),style:t.labelMedium?.copyWith(color:c.onSurfaceVariant,fontWeight:FontWeight.w800,letterSpacing:.4)),
        ])),
        // Folders inside one git repo report the same changes: one card.
        for(final (i,p) in mergeSameRepo(d.projects).indexed)
          EnterStagger(key:ValueKey('${d.id}:${p.projectId}'),index:i,child:ProjectCard(device:d,project:p)),
      ],
      if(preview)...[
        const SectionLabel('Design preview'),
        const PreviewNotice(),
        TextField(onChanged:(v)=>setState(()=>query=v),decoration:const InputDecoration(prefixIcon:Icon(Icons.search),hintText:'Find a project')),
        const SizedBox(height:16),
        if(names.isEmpty) const EmptyPanel(icon:Icons.search_off,title:'No matching projects',message:'Try a different project name.'),
        for(final name in names)
          Panel(child:ExpansionTile(
            tilePadding:EdgeInsets.zero,childrenPadding:const EdgeInsets.only(top:8),
            leading:const Icon(Icons.folder_outlined),title:Text(name,style:const TextStyle(fontWeight:FontWeight.w700)),
            subtitle:Text('${previewSessions.where((s)=>s.project==name).length} sessions · ${tasks.where((t)=>t.project==name).length} queued'),
            children:[
              for(final s in previewSessions.where((s)=>s.project==name)) SessionCard(session:s,interaction:interactions[s.id]),
              for(final t in tasks.where((t)=>t.project==name)) ListTile(contentPadding:EdgeInsets.zero,leading:const Icon(Icons.schedule),title:Text(t.title),subtitle:Text('${t.provider} · sample task')),
            ],
          )),
      ],
    ]);
  }
}

/// Folders in one git repository report the same branch and changes (an
/// agent that ran in `src/` and in the repo root, or an older agent that named
/// projects after the subfolder). Show each repository once, under the name
/// most of its entries share, with the newest test or build result of the group.
List<Project> mergeSameRepo(List<Project> projects){
  String? sig(Project p)=>p.isGit&&p.changedCount>0?'${p.branch}|${p.changedCount}|${[for(final f in p.files) '${f.status}${f.path}${f.added}/${f.deleted}'].join(',')}':null;
  final groups=<String,List<Project>>{};
  final order=<Object>[];
  for(final p in projects){
    final k=sig(p);
    if(k==null){order.add(p);continue;}
    if(!groups.containsKey(k))order.add(k);
    groups.putIfAbsent(k,()=>[]).add(p);
  }
  return [for(final o in order) if(o is Project) o else (){
    final g=groups[o]!..sort((a,b)=>b.updatedAt.compareTo(a.updatedAt));
    // The name most entries share (the repo root, from newer agents); ties go
    // to the newest entry.
    final count=<String,int>{};
    for(final p in g){count[p.name]=(count[p.name]??0)+1;}
    final head=g.firstWhere((p)=>count[p.name]==count.values.reduce((a,b)=>a>b?a:b));
    CheckResult? check;
    for(final p in g){final c=p.lastCheck;if(c!=null&&(check==null||c.at.isAfter(check.at)))check=c;}
    return Project(projectId:head.projectId,name:head.name,branch:head.branch,ahead:head.ahead,behind:head.behind,files:head.files,moreFiles:head.moreFiles,updatedAt:head.updatedAt,lastCheck:check);
  }()];
}
