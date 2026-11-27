import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'preview_interactions.dart';
import '../../core/models.dart';
import '../../shared/components.dart';

class SessionDetailPage extends ConsumerStatefulWidget {
  const SessionDetailPage({super.key,required this.session});
  final SessionPreview session;
  @override
  ConsumerState<SessionDetailPage> createState()=>_SessionDetailPageState();
}
class _SessionDetailPageState extends ConsumerState<SessionDetailPage> {
  final composer=TextEditingController();
  final scroll=ScrollController();
  @override
  void dispose(){composer.dispose();scroll.dispose();super.dispose();}
  void addDraft(){
    final text=composer.text.trim();
    if(text.isEmpty)return;
    if(!ref.read(previewInteractionsProvider.notifier).addDraft(widget.session.id,text))return;
    composer.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {if(mounted&&scroll.hasClients)scroll.jumpTo(scroll.position.maxScrollExtent);});
    FocusScope.of(context).unfocus();
  }
  Future<void> review() async {
    final result=await showModalBottomSheet<String>(context:context,showDragHandle:true,isScrollControlled:true,useSafeArea:true,builder:(context)=>SafeArea(child:SingleChildScrollView(padding:const EdgeInsets.all(24),child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      const PreviewNotice(),
      Text('Review sample permission',style:Theme.of(context).textTheme.headlineSmall),
      const SizedBox(height:12),const Text('Illustrative action: inspect a database migration file. No command will run.'),
      const SizedBox(height:16),
      const Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text('Example command'),SizedBox(height:8),SelectableText('git diff -- migrations/',style:TextStyle(fontFamily:'monospace')),SizedBox(height:8),Text('Scope: sample project · read-only example')])),
      FilledButton(onPressed:()=>Navigator.pop(context,'Approved in preview'),child:const Text('Simulate approve once')),
      OutlinedButton(onPressed:()=>Navigator.pop(context,'Denied in preview'),child:const Text('Simulate deny')),
    ]))));
    if(mounted&&result!=null)ref.read(previewInteractionsProvider.notifier).decide(widget.session.id,result);
  }
  @override
  Widget build(BuildContext context) {
    final s=widget.session;
    final interaction=ref.watch(previewInteractionsProvider)[s.id]??const PreviewInteraction();
    final decision=interaction.decision;
    final messages=interaction.drafts;
    final c=Theme.of(context).colorScheme;
    return DefaultTabController(length:2,child:Scaffold(
      appBar:AppBar(title:Text(s.provider),bottom:const TabBar(tabs:[Tab(text:'Conversation'),Tab(text:'Activity')])),
      body:SafeArea(child:TabBarView(children:[
        Column(children:[
          Expanded(child:ListView(controller:scroll,padding:const EdgeInsets.all(16),children:[
            const PreviewNotice(),
            Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
              Text(s.project,style:Theme.of(context).textTheme.labelLarge),
              const SizedBox(height:6),Text(s.task,style:Theme.of(context).textTheme.titleLarge),
              const SizedBox(height:10),StatusPill(decision==null?s.status:'Reviewed · sample',active:s.status=='Running'),
            ])),
            _Bubble(label:'You · example',text:s.task,mine:true),
            _Bubble(label:'${s.provider} · example',text:s.status=='Needs input'?'I need your confirmation before inspecting the migration changes.':'I am reviewing the relevant files and will report the result.',mine:false),
            if(s.status=='Needs input') Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
              Row(children:[Icon(Icons.shield_outlined,color:c.primary),const SizedBox(width:8),const Expanded(child:Text('Sample permission request',style:TextStyle(fontWeight:FontWeight.w700)))]),
              const SizedBox(height:10),Text(decision??'Waiting for your review (illustration).'),
              const SizedBox(height:12),OutlinedButton(onPressed:decision==null?review:null,child:const Text('Review request')),
            ])),
            for(final text in messages) _Bubble(label:'Local draft · not sent',text:text,mine:true),
          ])),
          Padding(padding:const EdgeInsets.fromLTRB(16,8,16,12),child:Row(crossAxisAlignment:CrossAxisAlignment.end,children:[
            Expanded(child:TextField(controller:composer,maxLines:4,minLines:1,maxLength:2000,decoration:const InputDecoration(hintText:'Write a local draft…',counterText:''))),
            const SizedBox(width:8),IconButton.filled(onPressed:messages.length>=20?null:addDraft,tooltip:'Add local draft (not sent)',icon:const Icon(Icons.add)),
          ])),
          if(messages.length>=20) const Padding(padding:EdgeInsets.all(8),child:Text('Preview draft limit reached. Reset preview in Settings to clear.')),
        ]),
        ListView(padding:const EdgeInsets.all(16),children:[
          const PreviewNotice(),
          const SectionLabel('Sample timeline'),
          for(final item in ['Task received','Workspace inspected',s.status=='Needs input'?'Waiting for permission':s.status=='Completed'?'Task completed':'Working on changes']) Panel(child:ListTile(contentPadding:EdgeInsets.zero,leading:const Icon(Icons.circle_outlined,size:18),title:Text(item),subtitle:const Text('Illustrative event · no real telemetry'))),
        ]),
      ])),
    ));
  }
}
class _Bubble extends StatelessWidget {
  const _Bubble({required this.label,required this.text,required this.mine});
  final String label,text;
  final bool mine;
  @override
  Widget build(BuildContext context) {
    final c=Theme.of(context).colorScheme;
    return Align(alignment:mine?Alignment.centerRight:Alignment.centerLeft,child:Container(
      constraints:const BoxConstraints(maxWidth:500),margin:const EdgeInsets.only(bottom:14),
      padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:mine?c.primaryContainer:c.surfaceContainerHighest,borderRadius:BorderRadius.circular(16)),
      child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[
        Text(label,style:Theme.of(context).textTheme.labelMedium?.copyWith(color:mine?c.onPrimaryContainer:c.onSurfaceVariant)),
        const SizedBox(height:6),SelectableText(text,style:TextStyle(color:mine?c.onPrimaryContainer:c.onSurface)),
      ]),
    ));
  }
}
