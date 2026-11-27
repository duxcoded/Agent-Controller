import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/models.dart';
import '../../core/state.dart';
import '../../shared/components.dart';
import 'observed_session_card.dart' show sessionStatusWord;
import '../approvals/approval_widgets.dart';
import 'session_chat.dart';

/// One observed agent session. Reads top-down: what state it is in and what
/// it is doing, when it was last seen, then the facts grouped by agent and
/// machine. Everything shown is the latest reported observation. The one
/// thing this page can do is answer a Claude Code permission prompt the PC
/// forwarded while Away is on.
class ObservedSessionDetailPage extends ConsumerWidget {
  const ObservedSessionDetailPage({super.key,required this.deviceId,required this.sessionKey,this.initialTab});
  final String deviceId,sessionKey;
  /// 0 = chat (the default; it shows pending approvals too), 1 = details.
  final int? initialTab;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final config=ref.watch(configProvider);
    final result=ref.watch(devicesProvider);
    Device? device;ObservedSession? session;
    if(config!=null&&!result.hasError){
      for(final d in result.valueOrNull??<Device>[]){
        if(d.id!=deviceId)continue;
        device=d;
        for(final s in d.sessions){if(s.key==sessionKey){session=s;break;}}
        break;
      }
    }
    final current=session;
    final currentDevice=device;
    final refresh=IconButton(tooltip:'Refresh session',onPressed:config==null?null:(){HapticFeedback.lightImpact();ref.invalidate(devicesProvider);},icon:const Icon(Icons.refresh_rounded));
    final details=PageFrame(title:'Session',subtitle:'',showAppBar:false,
      onRefresh:()async{if(config!=null){try{ref.invalidate(devicesProvider);await ref.read(devicesProvider.future);}catch(_){}}},
      children:[
        if(result.isLoading&&!result.hasValue)const Center(child:Padding(padding:EdgeInsets.all(20),child:CircularProgressIndicator())),
        if(current==null||currentDevice==null)...[
          if(!result.isLoading||result.hasError)
            EmptyPanel(icon:Icons.cloud_off_outlined,title:'Session unavailable',message:config==null?'Reconnect to your relay in Settings.':result.hasError?'Unable to load the latest snapshot.':'This session is no longer in the current bounded snapshot. Its current state is unknown.'),
        ]else...[
          EnterStagger(index:0,child:_Hero(session:current,device:currentDevice,hasApproval:currentDevice.approvalFor(current.key)!=null)),
          if(currentDevice.approvalFor(current.key) case final approval?) ApprovalCard(key:ValueKey(approval.approvalId),device:currentDevice,approval:approval),
          EnterStagger(index:1,child:_Timing(session:current)),
          const SectionLabel('About'),
          EnterStagger(index:2,child:Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.xs),child:Column(children:[
            FactRow(label:'Project folder',value:current.project,missing:'Not reported',monospace:true),
            FactRow(label:'Provider',value:current.provider==null?null:current.providerLabel,missing:'Not identified'),
            // The hero already shows a live tool; only an older one needs a row.
            if(current.activityLabel==null) FactRow(label:'Latest tool',value:current.activity,note:current.activity!=null?'last reported':null,missing:'Not reported',monospace:true),
            FactRow(label:'PC',value:currentDevice.name,last:true,trailing:Row(mainAxisSize:MainAxisSize.min,children:[
              StatusDot(color:currentDevice.online?Theme.of(context).colorScheme.primary:Theme.of(context).colorScheme.onSurfaceVariant,size:7),
              const SizedBox(width:6),
              Text(currentDevice.online?'Online':'Offline',style:Theme.of(context).textTheme.bodySmall?.copyWith(color:Theme.of(context).colorScheme.onSurfaceVariant)),
            ])),
          ]))),
          const SizedBox(height:Gap.md),
          EnterStagger(index:3,child:_Technical(session:current,device:currentDevice)),
          const _MonitorOnlyNote(),
        ],
      ]);
    // The conversation first, details beside it. State and freshness sit
    // under the title so they stay visible on both tabs.
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final pending=current!=null&&currentDevice?.approvalFor(current.key)!=null;
    final running=current!=null&&current.observed&&current.status=='running';
    final tone=current==null?c.onSurfaceVariant:(current.waiting||pending)?c.tertiary:running?c.primary:c.secondary;
    return DefaultTabController(length:2,initialIndex:initialTab??0,child:Scaffold(
      appBar:AppBar(toolbarHeight:64,actions:[refresh],
        title:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(current?.title??'Session',style:t.titleLarge,maxLines:1,overflow:TextOverflow.ellipsis),
          if(current!=null) Row(children:[
            StatusDot(color:tone,size:7),const SizedBox(width:6),
            Flexible(child:Text('${pending?'Needs you':sessionStatusWord(current)} · updated ${clockTime(current.lastObservedAt)}',
              style:t.labelMedium?.copyWith(color:c.onSurfaceVariant),overflow:TextOverflow.ellipsis)),
          ]),
        ]),
        bottom:const TabBar(tabs:[Tab(text:'Chat'),Tab(text:'Details')])),
      body:TabBarView(children:[SessionChat(deviceId:deviceId,sessionKey:sessionKey),details])));
  }
}

/// State, title, current tool and — when the agent is blocked on the user —
/// what it is waiting for and where to answer it.
class _Hero extends StatelessWidget {
  const _Hero({required this.session,required this.device,this.hasApproval=false});
  final ObservedSession session;
  final Device device;
  final bool hasApproval;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final running=session.observed&&session.status=='running';
    final failed=session.observed&&['failed','interrupted','rate_limited'].contains(session.status);
    final accent=session.waiting?c.tertiary:failed?c.error:null;
    final subtitle=session.project!=null?'${session.providerLabel} · ${device.name}':device.name;
    final waitingWhy=session.status=='waiting_approval'?'Asking for permission to continue':'Waiting for your reply';
    return Panel(accent:accent,padding:const EdgeInsets.all(Gap.lg+Gap.xs),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      StatusPill(session.label,active:running,live:running,color:accent),
      const SizedBox(height:Gap.md),
      Text(session.title,style:t.headlineSmall,maxLines:2,overflow:TextOverflow.ellipsis),
      const SizedBox(height:Gap.xs),
      Row(children:[
        if(session.provider!=null)...[AgentLogo(provider:session.provider,label:session.providerLabel,size:18),const SizedBox(width:Gap.sm)],
        Flexible(child:Text(subtitle,style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))),
      ]),
      if(session.activityLabel!=null)...[
        const SizedBox(height:Gap.lg),
        Container(padding:const EdgeInsets.symmetric(horizontal:Gap.md,vertical:Gap.sm+2),
          decoration:BoxDecoration(color:c.primary.withValues(alpha:.08),borderRadius:BorderRadius.circular(10),border:Border.all(color:c.primary.withValues(alpha:.22))),
          child:Row(children:[
            Icon(Icons.bolt_rounded,size:18,color:c.primary),const SizedBox(width:Gap.sm),
            Text('Using ',style:t.bodyMedium),
            Flexible(child:Text(toolName(session.activity!),style:mono(t.bodyMedium)?.copyWith(color:c.primary,fontWeight:FontWeight.w500),overflow:TextOverflow.ellipsis)),
          ])),
      ],
      if(session.waiting&&!hasApproval)...[
        const SizedBox(height:Gap.lg),
        Container(width:double.infinity,padding:const EdgeInsets.all(Gap.md),
          decoration:BoxDecoration(color:c.tertiary.withValues(alpha:.08),borderRadius:BorderRadius.circular(10),border:Border.all(color:c.tertiary.withValues(alpha:.25))),
          child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text(waitingWhy,style:t.titleSmall?.copyWith(color:c.tertiary)),
            const SizedBox(height:2),
            Text(session.status=='waiting_input'?'Reply on ${device.name}.'
                :device.away?.on==true?'Answer it on ${device.name}. If the PC forwards it, it shows up here.'
                :device.away!=null?'Answer it on ${device.name}, or turn on Away for that PC to approve from this phone.'
                :'Answer it on ${device.name}.',
              style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
          ])),
      ],
      if(session.freshness=='stale')...[
        const SizedBox(height:Gap.md),
        Text('Observation is stale. Current activity cannot be confirmed.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
      ],
    ]));
  }
}

/// Two numbers worth a glance: when the agent was last seen and how many
/// requests it reported waiting.
class _Timing extends StatelessWidget {
  const _Timing({required this.session});
  final ObservedSession session;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final stamp=formatTimestamp(session.lastObservedAt);
    final ago=stamp.contains(' · ')?stamp.split(' · ').last:'';
    final pendingKnown=session.freshness!='stale';
    Widget tile(String label,String value,String note,{Color? color})=>Expanded(child:Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Text(label,style:t.labelMedium?.copyWith(color:c.onSurfaceVariant)),
      const SizedBox(height:Gap.sm),
      SizedBox(height:30,child:Align(alignment:Alignment.centerLeft,child:Text(value,style:mono(t.headlineSmall)?.copyWith(fontWeight:FontWeight.w500,height:1,color:color),maxLines:1,overflow:TextOverflow.ellipsis))),
      const SizedBox(height:Gap.xs),
      Text(note,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant),maxLines:1,overflow:TextOverflow.ellipsis),
    ])));
    return Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
      tile(session.settled?'Last active':'Last observed',clockTime(session.lastObservedAt),ago),
      const SizedBox(width:Gap.md),
      tile('Pending requests',pendingKnown?'${session.pendingCount}':'—',pendingKnown?'as reported':'unknown while stale',
        color:pendingKnown&&session.pendingCount>0?c.tertiary:null),
    ]);
  }
}

/// Troubleshooting facts, folded away: raw state, source, host, collector
/// and the full session ID (copyable) for matching against the PC.
class _Technical extends StatelessWidget {
  const _Technical({required this.session,required this.device});
  final ObservedSession session;
  final Device device;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return Panel(padding:EdgeInsets.zero,child:Theme(data:Theme.of(context).copyWith(dividerColor:Colors.transparent),child:ExpansionTile(
      title:Text('Technical details',style:t.titleSmall),
      tilePadding:const EdgeInsets.symmetric(horizontal:Gap.lg),
      childrenPadding:const EdgeInsets.fromLTRB(Gap.lg,0,Gap.xs,Gap.sm),
      children:[
        Padding(padding:const EdgeInsets.only(right:Gap.md),child:Column(children:[
          FactRow(label:'Last known state',value:session.lastKnownStatus.replaceAll('_',' ')),
          FactRow(label:'Source',value:session.source.replaceAll('_',' ')),
          FactRow(label:'Host',value:session.host,missing:'Unknown',monospace:true),
          FactRow(label:'Collector',value:!device.online?'Unavailable':device.collectorEnabled==true?'Enabled':device.collectorEnabled==false?'Disabled':'Unknown',last:true),
        ])),
        Row(children:[
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text('Session ID',style:t.labelMedium?.copyWith(color:c.onSurfaceVariant)),
            const SizedBox(height:2),
            SelectableText(session.key,style:mono(t.bodySmall)?.copyWith(color:c.onSurface)),
          ])),
          IconButton(tooltip:'Copy session ID',icon:const Icon(Icons.copy_rounded,size:20),onPressed:()async{
            await Clipboard.setData(ClipboardData(text:session.key));
            HapticFeedback.selectionClick();
            if(context.mounted)ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Session ID copied')));
          }),
        ]),
      ])));
  }
}

class _MonitorOnlyNote extends StatelessWidget {
  const _MonitorOnlyNote();
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final style=Theme.of(context).textTheme.bodySmall?.copyWith(color:c.onSurfaceVariant);
    return Padding(padding:const EdgeInsets.only(top:Gap.md,bottom:Gap.xl),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Icon(Icons.lock_outline_rounded,size:16,color:c.onSurfaceVariant),const SizedBox(width:Gap.sm),
      Expanded(child:Text('You can reply in Chat when Remote control on the PC allows this folder; otherwise the session is view-only here. Permission requests reach this phone while Away is on for that PC.',style:style)),
    ]));
  }
}
