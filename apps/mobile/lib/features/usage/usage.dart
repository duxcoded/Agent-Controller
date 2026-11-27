import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/state.dart';
import '../../core/models.dart';
import '../../shared/components.dart';

/// Time until a reported reset: `in 42 min`, `in 1 h 42 min`, `in 3 days`.
/// A reset already in the past is said plainly rather than counted.
String untilText(DateTime at,{DateTime? now}){
  final d=at.difference(now??DateTime.now());
  if(d.isNegative)return 'reset time has passed';
  if(d.inMinutes<1)return 'in under a minute';
  if(d.inMinutes<60)return 'in ${d.inMinutes} min';
  if(d.inHours<24){final m=d.inMinutes%60;return m==0?'in ${d.inHours} h':'in ${d.inHours} h $m min';}
  final days=(d.inHours/24).round();
  return 'in $days day${days==1?'':'s'}';
}

/// Colour of a quota bar: calm until it starts to matter.
Color quotaTone(ColorScheme c,int usedPercent)=>usedPercent>=90?c.error:usedPercent>=70?c.tertiary:c.primary;

class UsagePage extends ConsumerWidget {
  const UsagePage({super.key});
  /// Always listed, with a hint when they have not reported yet.
  static const pinned=['claude-code','codex'];
  @override
  Widget build(BuildContext context,WidgetRef ref) {
    final result=ref.watch(devicesProvider);
    final config=ref.watch(configProvider);
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final devices=config!=null&&!result.hasError?result.valueOrNull??<Device>[]:<Device>[];
    final any=devices.any((d)=>d.quotas.isNotEmpty);
    // Claude Code and Codex first, then every other agent in the order PCs report them.
    final providers=[...pinned,for(final d in devices) for(final q in d.quotas) q.provider].toSet().toList();
    return PageFrame(title:'Usage',subtitle:'',
      onRefresh:()async{if(config!=null){try{ref.invalidate(devicesProvider);await ref.read(devicesProvider.future);}catch(_){}}},
      children:[
        Text(any?'Account limits':'No usage reported yet',style:t.headlineSmall),
        const SizedBox(height:Gap.xs),
        Text('Know what is left before you hand an agent more work.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
        const SizedBox(height:Gap.lg),
        if(config==null) const EmptyPanel(icon:Icons.link_off_rounded,title:'This phone is not paired',message:'Pair with your relay to see the usage of your agents\' accounts.')
        else if(result.hasError) EmptyPanel(icon:Icons.cloud_off_rounded,title:'Unable to load usage',message:'Check your relay connection.',action:OutlinedButton(onPressed:()=>ref.invalidate(devicesProvider),child:const Text('Retry')))
        else for(final (i,provider) in providers.indexed)...[
          for(final d in devices)
            if(d.quotaFor(provider) case final q?)
              EnterStagger(index:i,child:_QuotaCard(
                providerId:provider,provider:q.label,device:d.name,showDevice:devices.length>1,observedAt:q.observedAt,recent:q.recent,allowed:q.ordinaryUsageAllowed,
                windows:[for(final w in q.windows)(label:w.label,used:w.usedPercent,resetsAt:w.resetsAt)])),
          if(pinned.contains(provider)&&!devices.any((d)=>d.quotaFor(provider)!=null)) EnterStagger(index:i,child:_NotReported(provider:provider)),
        ],
        Padding(padding:const EdgeInsets.only(top:Gap.md,bottom:Gap.xl),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Icon(Icons.info_outline_rounded,size:16,color:c.onSurfaceVariant),const SizedBox(width:Gap.sm),
          Expanded(child:Text('Limits belong to the account, not the PC: PCs on the same account share them, so do not add them up. Old readings show as unknown, never as zero.',
            style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
        ])),
      ]);
  }
}

/// A provider with no recent reading: say so, and how it gets one.
class _NotReported extends StatelessWidget {
  const _NotReported({required this.provider});
  final String provider;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final claude=provider=='claude-code';
    return Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Row(children:[
        AgentLogo(provider:claude?'claude-code':'codex',size:20),const SizedBox(width:Gap.sm),
        Expanded(child:Text(claude?'Claude Code':'Codex',style:t.titleMedium)),
        StatusPill('Not reported yet',active:false,color:c.onSurfaceVariant),
      ]),
      const SizedBox(height:Gap.sm),
      Text(claude
          ?'To see it, turn on Share Claude usage in Pygg Sync on your PC, then use Claude Code once.'
          :'To see it, use Codex once on a PC with Pygg Sync. It shows up a few minutes later.',
        style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
    ]));
  }
}

typedef QuotaRow=({String label,int used,DateTime? resetsAt});

/// One provider's limits on one PC: a bar per window, coloured by how close
/// it is to the limit, with the reported reset time.
class _QuotaCard extends StatelessWidget {
  const _QuotaCard({required this.providerId,required this.provider,required this.device,required this.observedAt,required this.allowed,required this.windows,this.showDevice=true,this.recent=true});
  final String providerId,provider,device;
  final bool showDevice,recent;
  final DateTime? observedAt;
  final bool? allowed;
  final List<QuotaRow> windows;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final stamp=observedAt==null?'':formatTimestamp(observedAt!);
    final ago=stamp.contains(' · ')?stamp.split(' · ').last:'';
    return Panel(padding:const EdgeInsets.all(Gap.lg+Gap.xs),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Row(children:[
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Row(children:[AgentLogo(provider:providerId,label:provider,size:20),const SizedBox(width:Gap.sm),Flexible(child:Text(provider,style:t.titleMedium))]),
          if(showDevice) Text('on $device',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
        ])),
        // Older readings say how old they are instead of looking live.
        recent?StatusPill('Reported${ago.isEmpty?'':' · $ago'}',active:true,live:true)
          :StatusPill('Updated ${ago.isEmpty?'earlier':ago}',active:false,color:c.onSurfaceVariant),
      ]),
      if(windows.isEmpty)...[
        const SizedBox(height:Gap.lg),
        Text('No usage windows in this reading.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
      ],
      for(final w in windows)...[
        const SizedBox(height:Gap.xl-Gap.xs),
        _WindowBar(row:w),
      ],
      ...[
        const SizedBox(height:Gap.lg),
        const Divider(),
        const SizedBox(height:Gap.md),
        Row(children:[
          Icon(allowed==true?Icons.check_rounded:allowed==false?Icons.block_rounded:Icons.help_outline_rounded,size:16,
            color:allowed==true?c.primary:allowed==false?c.error:c.onSurfaceVariant),
          const SizedBox(width:Gap.sm),
          Expanded(child:Text(allowed==null?'Included usage: unknown':allowed!?'Included usage allowed when observed':'Included usage not allowed when observed',
            style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
        ]),
      ],
    ]));
  }
}

class _WindowBar extends StatelessWidget {
  const _WindowBar({required this.row});
  final QuotaRow row;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final used=row.used.clamp(0,100);
    final tone=quotaTone(c,used);
    final reset=row.resetsAt;
    return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Row(crossAxisAlignment:CrossAxisAlignment.end,children:[
        Expanded(child:Text(row.label,style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))),
        RollingNumber('${row.used}',style:mono(t.headlineSmall)?.copyWith(fontWeight:FontWeight.w500,height:1,color:used>=70?tone:c.onSurface)),
        Text('%',style:mono(t.bodyMedium)?.copyWith(color:c.onSurfaceVariant)),
      ]),
      const SizedBox(height:Gap.sm+2),
      Semantics(label:'Reported usage, ${row.label}',value:'${row.used} percent used',child:ClipRRect(borderRadius:BorderRadius.circular(4),
        child:TweenAnimationBuilder<double>(
          tween:Tween(begin:0,end:used/100),
          duration:MediaQuery.of(context).disableAnimations?Duration.zero:const Duration(milliseconds:600),
          curve:Curves.easeOutCubic,
          builder:(_,v,__)=>LinearProgressIndicator(value:v,minHeight:6,color:tone,backgroundColor:c.surfaceContainerHighest)))),
      const SizedBox(height:Gap.sm),
      Text(row.used>100?'Over the limit${reset==null?'':' · resets ${clockTime(reset)}, ${untilText(reset)}'}':reset==null?'Reset time not reported':'${100-used}% left · resets ${clockTime(reset)}, ${untilText(reset)}',
        style:mono(t.labelSmall)?.copyWith(color:c.onSurfaceVariant)),
    ]);
  }
}
