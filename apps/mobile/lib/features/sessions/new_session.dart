import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import '../../shared/components.dart';
import '../remote/remote_widgets.dart';

/// The + button: start a Claude Code session in a folder the PC allows.
/// When nothing can be started yet, the sheet says why instead of hiding.
Future<void> showNewSession(BuildContext context,WidgetRef ref)async{
  final config=ref.read(configProvider);
  final devices=config==null?const <Device>[]:(ref.read(devicesProvider).valueOrNull??const <Device>[]);
  final ready=devices.where((d)=>d.remoteControl&&d.online&&d.workspaces.isNotEmpty).toList();
  await showModalBottomSheet<void>(context:context,isScrollControlled:true,showDragHandle:true,useSafeArea:true,
    builder:(_)=>NewSessionSheet(paired:config!=null,devices:devices,ready:ready));
}

class NewSessionSheet extends StatefulWidget {
  const NewSessionSheet({super.key,required this.paired,required this.devices,required this.ready});
  final bool paired;
  final List<Device> devices,ready;
  @override
  State<NewSessionSheet> createState()=>_NewSessionSheetState();
}

class _NewSessionSheetState extends State<NewSessionSheet> {
  late Device? pc=widget.ready.isEmpty?null:widget.ready.first;
  String agent='claude-code';
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final enabled=widget.devices.where((d)=>d.remoteControl).toList();
    final why=!widget.paired?'Pair this phone with your relay first.'
      :widget.devices.isEmpty?'No PC is registered yet. Install Pygg Sync on a PC first.'
      :enabled.isEmpty?'Remote control is off on ${widget.devices.length==1?widget.devices.first.name:'every PC'}. Turn it on in Pygg Sync on the PC and add the folders Claude may work in.'
      :enabled.every((d)=>!d.online)?'The PC with Remote control is offline.'
      :'Add a folder under Remote control in Pygg Sync on the PC.';
    return SingleChildScrollView(padding:EdgeInsets.fromLTRB(Gap.xl,0,Gap.xl,Gap.xl+MediaQuery.viewInsetsOf(context).bottom),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Text('New session',style:t.titleLarge),
      const SizedBox(height:Gap.lg),
      Text('Agent',style:t.labelMedium?.copyWith(color:c.onSurfaceVariant)),
      const SizedBox(height:Gap.xs),
      Wrap(spacing:Gap.sm,runSpacing:Gap.sm,children:[
        for(final (id,name) in const [('claude-code','Claude Code'),('codex','Codex')]) ChoiceChip(showCheckmark:false,
          avatar:AgentLogo(provider:id,label:name,size:18),label:Text(name),selected:agent==id,
          onSelected:(_)=>setState(()=>agent=id)),
      ]),
      const SizedBox(height:Gap.xs),
      Text('Other agents can be watched and approved, not started, yet.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
      const SizedBox(height:Gap.lg),
      if(pc==null)...[
        Panel(color:c.surfaceContainerHigh,child:Text(why,style:t.bodyMedium)),
        if(!widget.paired) FilledButton(onPressed:(){Navigator.of(context).pop();context.push('/settings');},child:const Text('Pair this phone')),
      ]
      else ...[
        if(widget.ready.length>1)...[
          Text('PC',style:t.labelMedium?.copyWith(color:c.onSurfaceVariant)),
          const SizedBox(height:Gap.xs),
          Wrap(spacing:Gap.sm,children:[for(final d in widget.ready) ChoiceChip(showCheckmark:false,label:Text(d.name),selected:pc!.id==d.id,onSelected:(_)=>setState(()=>pc=d))]),
          const SizedBox(height:Gap.md),
        ],
        RunForm(key:ValueKey(pc!.id),device:pc!,agent:agent,onSent:()=>Navigator.of(context).maybePop()),
      ],
      const SizedBox(height:Gap.lg),
      const Divider(height:1),
      Align(alignment:Alignment.centerLeft,child:TextButton.icon(onPressed:(){Navigator.of(context).pop();GoRouter.of(context).push('/ssh');},icon:const Icon(Icons.terminal_rounded,size:18),label:const Text('Open an SSH terminal instead'))),
    ]));
  }
}
