import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/state.dart';
import '../../core/models.dart';
import '../../shared/components.dart';
import 'preview_interactions.dart';
import 'session_card.dart';
import 'observed_session_card.dart';
import 'observed_sessions.dart';

class SessionsPage extends ConsumerStatefulWidget {
  const SessionsPage({super.key});
  @override
  ConsumerState<SessionsPage> createState()=>_SessionsPageState();
}
class _SessionsPageState extends ConsumerState<SessionsPage> {
  String filter='All',provider='All providers',query='';
  String observedQuery='';
  String? observedProvider;
  SessionFilter observedFilter=SessionFilter.all;
  int visible=30;
  /// One list for every agent, in sections by state: what needs you, what
  /// runs, then everything else (newest first).
  List<Widget> _sections(List<ObservedRow> rows){
    final needs=[for(final r in rows) if(r.$2.waiting||r.$1.approvalFor(r.$2.key)!=null) r];
    final running=[for(final r in rows) if(!needs.contains(r)&&r.$2.observed&&r.$2.status=='running') r];
    final rest=[for(final r in rows) if(!needs.contains(r)&&!running.contains(r)&&r.$2.observed) r];
    // Not reported since the PC's agent restarted: last, under a quiet
    // header, so they do not read as broken sessions.
    final unconfirmed=[for(final r in rows) if(!needs.contains(r)&&!running.contains(r)&&!r.$2.observed) r];
    final out=<Widget>[];
    var i=0;
    void section(String label,List<ObservedRow> list){
      if(list.isEmpty)return;
      out.add(_Day(label));
      for(final r in list){out.add(EnterStagger(key:ValueKey('${r.$1.id}:${r.$2.key}'),index:i++,child:ObservedSessionCard(device:r.$1,session:r.$2)));}
    }
    section('Needs you',needs);section('Running',running);section('Earlier',rest);section('Not confirmed',unconfirmed);
    return out;
  }

  @override
  Widget build(BuildContext context){
    final preview=ref.watch(previewProvider);
    final config=ref.watch(configProvider);
    final data=ref.watch(devicesProvider);
    final devices=config!=null&&data.hasValue&&!data.hasError?(data.valueOrNull??<Device>[]):<Device>[];
    final observed=observedRows(devices);
    final providerOptions=<String,String>{for(final row in observed) row.$2.provider??'unknown':row.$2.providerLabel};
    final selectedProvider=providerOptions.containsKey(observedProvider)?observedProvider:null;
    final filtered=observed.where((row)=>matchesObserved(row,query:observedQuery,provider:selectedProvider,filter:observedFilter)).toList();
    final interactions=ref.watch(previewInteractionsProvider);
    final items=previewSessions.where((s){
      final status=previewStatus(s,interactions[s.id]);
      return (filter=='All'||status==filter)&&(provider=='All providers'||s.provider==provider)&&
        '${s.provider} ${s.project} ${s.task}'.toLowerCase().contains(query.trim().toLowerCase());
    }).toList();
    return PageFrame(title:'Sessions',subtitle:'',
      onRefresh:() async {if(config!=null){try{ref.invalidate(devicesProvider);await ref.read(devicesProvider.future);}catch(_){}}},
      
      children:[
      if(config!=null&&data.isLoading&&!data.hasValue) const Center(child:Padding(padding:EdgeInsets.all(16),child:Column(children:[SyncMascot(MascotPose.syncing),Text('Loading sessions…'),SizedBox(height:8),CircularProgressIndicator()]))),
      if(config!=null&&data.hasError) EmptyPanel(mascot:MascotPose.error,icon:Icons.cloud_off,title:'Unable to load sessions',message:'Check your relay connection.',action:OutlinedButton(onPressed:()=>ref.invalidate(devicesProvider),child:const Text('Retry'))),
      if(config==null) const EmptyPanel(mascot:MascotPose.waiting,icon:Icons.terminal_rounded,title:'No session data available',message:'This phone is not paired. Pair it with your relay in Settings to see observed sessions.'),
      if(config!=null&&observed.isEmpty&&!data.isLoading&&!data.hasError) const EmptyPanel(mascot:MascotPose.waiting,icon:Icons.terminal_rounded,title:'No session data available',message:'No connector observations reported. Missing data does not prove agents are idle.'),
      if(observed.isNotEmpty)...[
        SearchBar(hintText:'Search project, tool, PC or session',leading:const Icon(Icons.search),elevation:const WidgetStatePropertyAll(0),
          backgroundColor:WidgetStatePropertyAll(Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha:.6)),
          padding:const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal:Gap.lg)),
          onChanged:(v)=>setState((){observedQuery=v;visible=30;})),
        const SizedBox(height:Gap.sm),
        _StateTabs(selected:observedFilter,counts:{for(final item in SessionFilter.values) item:observed.where((r)=>matchesObserved(r,query:observedQuery,provider:selectedProvider,filter:item)).length},
          onSelect:(f)=>setState((){observedFilter=f;visible=30;})),
        if(providerOptions.length>1) Padding(padding:const EdgeInsets.only(top:Gap.sm),child:SizedBox(height:40,child:ListView(scrollDirection:Axis.horizontal,clipBehavior:Clip.none,children:[
          Padding(padding:const EdgeInsets.only(right:Gap.sm),child:ChoiceChip(showCheckmark:false,label:const Text('All agents'),selected:selectedProvider==null,onSelected:(_)=>setState((){observedProvider=null;visible=30;}))),
          for(final p in providerOptions.entries) Padding(padding:const EdgeInsets.only(right:Gap.sm),child:ChoiceChip(showCheckmark:false,avatar:p.key=='unknown'?null:AgentLogo(provider:p.key,label:p.value,size:16),label:Text(p.value),selected:selectedProvider==p.key,onSelected:(_)=>setState((){observedProvider=p.key;visible=30;}))),
        ]))),
        Padding(padding:const EdgeInsets.only(top:Gap.md),child:Text('${filtered.length} of ${observed.length} sessions · latest relay snapshot',style:Theme.of(context).textTheme.labelMedium?.copyWith(color:Theme.of(context).colorScheme.onSurfaceVariant))),
        if(filtered.isEmpty) const EmptyPanel(icon:Icons.search_off,title:'No matching sessions',message:'Change the agent, status or search filter.'),
        ..._sections(filtered.take(visible).toList()),
        if(filtered.length>visible) OutlinedButton(onPressed:()=>setState(()=>visible+=30),child:const Text('Show more')),
        Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Text('Refreshes while open · at most 24 sessions per PC.',style:Theme.of(context).textTheme.bodySmall?.copyWith(color:Theme.of(context).colorScheme.onSurfaceVariant))),
      ],

      if(preview)...[
        const SectionLabel('Design preview'),
        const PreviewNotice(),
        TextField(onChanged:(v)=>setState(()=>query=v),decoration:const InputDecoration(prefixIcon:Icon(Icons.search),hintText:'Search sessions')),
        const SizedBox(height:12),
        Wrap(spacing:8,runSpacing:8,children:[for(final p in ['All providers','Claude Code','Codex']) ChoiceChip(label:Text(p),selected:provider==p,onSelected:(_)=>setState(()=>provider=p))]),
        const SizedBox(height:6),
        Wrap(spacing:8,runSpacing:8,children:[for(final s in ['All','Running','Needs input','Completed','Reviewed']) FilterChip(label:Text(s),selected:filter==s,onSelected:(_)=>setState(()=>filter=s))]),
        SectionLabel('${items.length} sample sessions'),
        if(items.isEmpty) const EmptyPanel(icon:Icons.search_off,title:'No matching sessions',message:'Try a different search or filter.'),
        for(final s in items) SessionCard(session:s,interaction:interactions[s.id]),
      ],
    ]);
  }
}

class _Day extends StatelessWidget {
  const _Day(this.label);
  final String label;
  @override
  Widget build(BuildContext context)=>Padding(padding:const EdgeInsets.fromLTRB(2,Gap.lg,2,Gap.sm),
    child:Text(label.toUpperCase(),style:Theme.of(context).textTheme.labelMedium?.copyWith(color:Theme.of(context).colorScheme.onSurfaceVariant,fontWeight:FontWeight.w800,letterSpacing:.4)));
}

/// Underlined state filter with live counts; states with nothing in them hide.
class _StateTabs extends StatelessWidget {
  const _StateTabs({required this.selected,required this.counts,required this.onSelect});
  final SessionFilter selected;
  final Map<SessionFilter,int> counts;
  final ValueChanged<SessionFilter> onSelect;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    String name(SessionFilter f)=>switch(f){SessionFilter.all=>'All',SessionFilter.running=>'Running',SessionFilter.waiting=>'Needs you',SessionFilter.idle=>'Idle',SessionFilter.finished=>'Ended',SessionFilter.unknown=>'Not confirmed'};
    const order=[SessionFilter.all,SessionFilter.waiting,SessionFilter.running,SessionFilter.idle,SessionFilter.finished,SessionFilter.unknown];
    return DecoratedBox(decoration:BoxDecoration(border:Border(bottom:BorderSide(color:c.outlineVariant))),child:SingleChildScrollView(scrollDirection:Axis.horizontal,child:Row(children:[
      for(final f in order) if(f==SessionFilter.all||f==selected||(counts[f]??0)>0) Semantics(button:true,selected:f==selected,label:'${name(f)}, ${counts[f]??0}',excludeSemantics:true,child:InkWell(onTap:()=>onSelect(f),child:Container(
        padding:const EdgeInsets.fromLTRB(2,Gap.sm+2,2,Gap.sm+2),margin:const EdgeInsets.only(right:Gap.lg+2),
        decoration:BoxDecoration(border:Border(bottom:BorderSide(color:f==selected?c.onSurface:Colors.transparent,width:2.5))),
        child:Row(children:[
          Text(name(f),style:t.titleSmall?.copyWith(fontWeight:f==selected?FontWeight.w800:FontWeight.w600,color:f==selected?c.onSurface:c.onSurfaceVariant)),
          const SizedBox(width:4),
          Text('${counts[f]??0}',style:t.labelSmall?.copyWith(color:c.onSurfaceVariant)),
        ])))),
    ])));
  }
}
