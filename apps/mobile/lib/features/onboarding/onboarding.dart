import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/state.dart';
import '../../shared/components.dart';

/// How Pygg Sync gets agent status from a PC to this phone, on one page:
/// the path the data takes, three steps to set it up, and exactly what is
/// and is not shared. One primary action at the end.
class OnboardingPage extends ConsumerWidget {
  const OnboardingPage({super.key});
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final paired=ref.watch(configProvider)!=null;
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return PageFrame(title:'Getting started',subtitle:'',children:[
      EnterStagger(index:0,child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Center(child:SyncMascot(paired?MascotPose.success:MascotPose.welcome,size:124)),
        if(paired)...[const StatusPill('This phone is paired',active:true),const SizedBox(height:Gap.md)],
        Text('Watch your AI agents from this phone',style:t.headlineSmall),
        const SizedBox(height:Gap.sm),
        Text('See which agents are working, which are waiting on you, and which PCs are online. With Away on for a PC, you can also allow or deny Claude Code permission prompts here, and with Remote control on you can start Claude Code in folders that PC allows.',
          style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
        const SizedBox(height:Gap.lg),
      ])),
      const EnterStagger(index:1,child:_FlowDiagram()),
      const SectionLabel('Set up'),
      EnterStagger(index:2,child:Panel(child:Column(children:[
        const _Step(n:1,title:'Run Pygg Sync on your PC',body:'Start the desktop app and connect your AI coding tools. It reports agent status to a relay you choose.'),
        _Step(n:2,title:'Create a pairing code on your relay',body:'Your HTTPS relay issues a one-time QR or code. It works once and expires after five minutes.',
          extra:Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Wrap(spacing:Gap.sm,runSpacing:Gap.sm,children:[
            StatusPill('Self-hosted relay',active:true),
            StatusPill('Pygg Sync Cloud · planned',active:false,color:c.onSurfaceVariant),
          ]))),
        const _Step(n:3,title:'Pair this phone',body:'In Settings, scan the QR or type the relay address and code. You can revoke this phone from the relay at any time.',last:true),
      ]))),
      const SectionLabel('What reaches this phone'),
      EnterStagger(index:3,child:Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        _Shared(ok:true,text:'Agent state, project folder name and the tool in use'),
        _Shared(ok:true,text:'PC name, online status and detected tools'),
        _Shared(ok:true,text:'While Away is on: the tool and a shortened command or file path for each permission request, secrets masked'),
        _Shared(ok:true,text:'With Remote control on: prompts you send from here and Claude\'s last reply for those tasks (secrets masked)'),
        _Shared(ok:false,text:'Prompts, conversation or source code'),
        _Shared(ok:false,text:'AI provider passwords or API keys',last:true),
      ]))),
      const SizedBox(height:Gap.md),
      FilledButton.icon(
        onPressed:()=>context.push('/settings'),
        icon:Icon(paired?Icons.settings_rounded:Icons.qr_code_scanner_rounded),
        label:Text(paired?'Open Settings':'Pair this phone')),
      const SizedBox(height:Gap.sm),
      Text('Only pair with a relay you trust.',textAlign:TextAlign.center,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
      // Local development relay hints only make sense in debug builds.
      if(kDebugMode)...[
        const SizedBox(height:Gap.lg),
        Theme(data:Theme.of(context).copyWith(dividerColor:Colors.transparent),child:ExpansionTile(
          tilePadding:EdgeInsets.zero,childrenPadding:const EdgeInsets.only(bottom:Gap.md),
          title:Text('Developer setup',style:t.titleSmall?.copyWith(color:c.onSurfaceVariant)),
          expandedCrossAxisAlignment:CrossAxisAlignment.start,
          children:[
            Text('Run the local relay and agent with the same PYGG_SYNC_DEV_TOKEN (32+ characters).',style:t.bodySmall),
            const SizedBox(height:Gap.sm),
            SelectableText('npm run dev:server\nnpm run native:agent',style:mono(t.bodySmall)),
            const SizedBox(height:Gap.sm),
            SelectableText('Android emulator http://10.0.2.2:8787 · iOS simulator http://127.0.0.1:8787',style:mono(t.labelSmall)?.copyWith(color:c.onSurfaceVariant)),
          ])),
      ],
      const SizedBox(height:Gap.xl),
    ]);
  }
}

/// PC → relay → phone, drawn with the app's own icons. Shows the path, not data.
class _FlowDiagram extends StatelessWidget {
  const _FlowDiagram();
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    Widget node(IconData icon,String label,{bool accent=false})=>Column(mainAxisSize:MainAxisSize.min,children:[
      IconBadge(icon:icon,size:48,color:accent?c.primary:c.onSurfaceVariant),
      const SizedBox(height:Gap.sm),
      Text(label,style:t.labelMedium?.copyWith(color:accent?c.onSurface:c.onSurfaceVariant),textAlign:TextAlign.center),
    ]);
    Widget link(String label)=>Expanded(child:Padding(padding:const EdgeInsets.only(bottom:26),child:Column(mainAxisSize:MainAxisSize.min,children:[
      Text(label,style:mono(t.labelSmall)?.copyWith(color:c.onSurfaceVariant),maxLines:1,overflow:TextOverflow.ellipsis),
      const SizedBox(height:4),
      Row(children:[
        Expanded(child:Container(height:1,color:c.outline)),
        Icon(Icons.chevron_right_rounded,size:16,color:c.outline),
      ]),
    ])));
    return Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.xl),child:Row(crossAxisAlignment:CrossAxisAlignment.center,children:[
      node(Icons.computer_rounded,'Your PC'),
      link('status'),
      node(Icons.dns_rounded,'Your relay'),
      link('HTTPS'),
      node(Icons.smartphone_rounded,'This phone',accent:true),
    ]));
  }
}

/// One numbered step on a vertical rail.
class _Step extends StatelessWidget {
  const _Step({required this.n,required this.title,required this.body,this.extra,this.last=false});
  final int n;
  final String title,body;
  final Widget? extra;
  final bool last;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return IntrinsicHeight(child:Row(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Column(children:[
        Container(width:28,height:28,alignment:Alignment.center,
          decoration:BoxDecoration(color:c.primary.withValues(alpha:.12),borderRadius:BorderRadius.circular(8),border:Border.all(color:c.primary.withValues(alpha:.35))),
          child:Text('$n',style:mono(t.labelMedium)?.copyWith(color:c.primary,fontWeight:FontWeight.w600))),
        if(!last) Expanded(child:Padding(padding:const EdgeInsets.symmetric(vertical:Gap.xs),child:Container(width:1,color:c.outlineVariant))),
      ]),
      const SizedBox(width:Gap.md),
      Expanded(child:Padding(padding:EdgeInsets.only(top:3,bottom:last?0:Gap.lg),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Text(title,style:t.titleSmall),
        const SizedBox(height:Gap.xs),
        Text(body,style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
        if(extra!=null) extra!,
      ]))),
    ]));
  }
}

class _Shared extends StatelessWidget {
  const _Shared({required this.ok,required this.text,this.last=false});
  final bool ok,last;
  final String text;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return Padding(padding:EdgeInsets.only(bottom:last?0:Gap.md),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Padding(padding:const EdgeInsets.only(top:2),child:Icon(ok?Icons.check_rounded:Icons.close_rounded,size:18,color:ok?c.primary:c.error)),
      const SizedBox(width:Gap.md),
      Expanded(child:Text(ok?text:'Never: $text',style:t.bodyMedium?.copyWith(color:ok?c.onSurface:c.onSurfaceVariant))),
    ]));
  }
}
