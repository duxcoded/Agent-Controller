import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/activity.dart';
import '../../core/state.dart';
import '../../core/models.dart';
import '../../core/approvals.dart';
import '../approvals/approval_widgets.dart';
import '../../shared/components.dart';
import '../../core/theme.dart';
import '../devices/devices.dart';
import '../notifications/notifications.dart';
import '../ssh/hosts/ssh_home_page.dart';
import '../sessions/preview_interactions.dart';
import '../sessions/session_card.dart';
import '../sessions/observed_session_card.dart';
import '../sessions/observed_sessions.dart';
import '../devices/secure_pairing.dart' show FaceToFacePrompts;
import '../../core/session.dart' show signedOutNoticeProvider;
import '../settings/scan_any.dart';

/// Fleet dashboard: overview, bento of real counts, agents (attention first),
/// machines and a short activity log. Every number comes from the relay
/// snapshot; nothing is estimated.
class OverviewPage extends ConsumerWidget {
  const OverviewPage({super.key});
  @override
  Widget build(BuildContext context,WidgetRef ref) {
    final config=ref.watch(configProvider);
    final result=ref.watch(devicesProvider);
    final devices=result.valueOrNull??[];
    final connected=config!=null && result.hasValue && !result.hasError;
    final online=devices.where((d)=>d.online).length;
    // Same priority order as the Sessions tab: waiting first, then running.
    final observed=connected?observedRows(devices):<ObservedRow>[];
    final waiting=observed.where((r)=>r.$2.waiting).toList();
    final running=observed.where((r)=>r.$2.observed&&r.$2.status=='running').toList();
    final idle=observed.where((r)=>r.$2.observed&&r.$2.status=='idle').length;
    final preview=ref.watch(previewProvider);
    final interactions=ref.watch(previewInteractionsProvider);
    final approvals=connected?ref.watch(pendingApprovalsProvider):const <(Device,Approval)>[];
    final previewWaiting=previewSessions.where((s)=>s.status=='Needs input'&&interactions[s.id]?.decision==null).toList();
    final needs=approvals.length>waiting.length?approvals.length:waiting.length;
    final state=config==null?_Band.quiet
      :!connected?_Band.offline
      :needs>0?_Band.waiting
      :running.isNotEmpty?_Band.running
      :_Band.quiet;
    final lastIdle=observed.where((r)=>r.$2.observed&&r.$2.status=='idle').map((r)=>r.$2.lastObservedAt).fold<DateTime?>(null,(a,b)=>a==null||b.isAfter(a)?b:a);
    final c=Theme.of(context).colorScheme;
    return PageFrame(title:'Pygg Sync',subtitle:'',headerColor:_StatusBand.fillOf(context,state),onRefresh:() async {if(config!=null){try{ref.invalidate(devicesProvider);await ref.read(devicesProvider.future);}catch(_){}}},
      header:_StatusBand(state:state,paired:config!=null,unverified:[for(final d in devices) if(d.privacy=='unverified') d.name],loading:result.isLoading&&!result.hasValue,needs:needs,running:running.length,online:online,total:devices.length),
      children:[
        const SizedBox(height:Gap.lg),
        if(connected) FaceToFacePrompts(devices:devices),
        // Not paired: SSH first and compact, so SSH-only users do not think
        // they must pair (Codex UX review).
        if(config==null)...[const SshHomeSection(),const SizedBox(height:Gap.md),ref.watch(signedOutNoticeProvider)!=null?const SignedOutNotice(scan:true):const _PairHero()]
        else if(approvals.isNotEmpty)...[
          for(final (d,a) in approvals) ApprovalCard(key:ValueKey(a.approvalId),device:d,approval:a,showSession:true),
        ],
        if(preview)...[
          const PreviewNotice(),
          for(final s in previewWaiting) SessionCard(session:s,interaction:interactions[s.id]),
          for(final s in previewSessions.where((s)=>s.status=='Running')) SessionCard(session:s,interaction:interactions[s.id]),
        ],
        if(connected)...[
          if(approvals.isEmpty) for(final (i,row) in waiting.indexed) EnterStagger(key:ValueKey('w:${row.$1.id}:${row.$2.key}'),index:i,child:ObservedSessionCard(device:row.$1,session:row.$2)),
          if(running.isNotEmpty)...[
            SectionLabel('Running now',action:'All sessions',onAction:()=>context.go('/sessions')),
            for(final (i,row) in running.take(3).indexed) EnterStagger(key:ValueKey('${row.$1.id}:${row.$2.key}'),index:i,child:ObservedSessionCard(device:row.$1,session:row.$2)),
          ],
          if(observed.isEmpty) const EmptyPanel(mascot:MascotPose.waiting,icon:Icons.terminal_rounded,title:'No agent sessions reported',message:'Sessions appear when a connected tool reports them. Missing data does not prove agents are idle.')
          else if(running.isEmpty&&idle>0) Panel(padding:EdgeInsets.zero,child:InkWell(onTap:()=>context.go('/sessions'),child:Padding(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.md+2),child:Row(children:[
            StatusPill('$idle session${idle==1?'':'s'} idle',active:false,color:c.secondary),
            const Spacer(),
            if(lastIdle!=null) Text('Last active ${clockTime(lastIdle)}',style:Theme.of(context).textTheme.bodySmall?.copyWith(color:c.onSurfaceVariant)),
            Icon(Icons.chevron_right_rounded,color:c.onSurfaceVariant),
          ])))),
          SectionLabel(devices.length==1?'PC':'PCs',action:devices.length>1?'View all':null,onAction:()=>context.push('/devices')),
          if(devices.isEmpty) const EmptyPanel(mascot:MascotPose.mobile,icon:Icons.computer_outlined,title:'No PCs reported',message:'Start Pygg Sync on your PC and pull to refresh.')
          else Panel(padding:EdgeInsets.zero,child:Column(children:[
            for(final (i,d) in devices.indexed)...[
              if(i>0) const Divider(height:1),
              _MachineRow(device:d),
              if(d.away!=null) Padding(padding:const EdgeInsets.fromLTRB(Gap.lg,0,Gap.md,Gap.xs),child:AwayTile(device:d,dense:true)),
            ],
          ])),
          const SshHomeSection(),
          SectionLabel('Latest activity',action:'See all',onAction:()=>context.push('/notifications')),
          const _ActivityLog(),
        ],
        if(config!=null && result.hasError) EmptyPanel(mascot:MascotPose.offline,icon:Icons.cloud_off_outlined,title:'Unable to refresh',message:'Check the relay URL, certificate and viewer credential in Settings.',action:OutlinedButton(onPressed:()=>ref.invalidate(devicesProvider),child:const Text('Retry'))),
      ]);
  }
}

enum _Band { quiet, running, waiting, offline }

/// The coloured top of Home. Its colour and sentence answer one question,
/// "do my agents need me?": orange = something needs you, green = working,
/// Pygg pink = all quiet, slate = the relay can't be reached.
class _StatusBand extends StatelessWidget {
  const _StatusBand({required this.state,required this.paired,this.unverified=const [],required this.loading,required this.needs,required this.running,required this.online,required this.total});
  final _Band state;
  final bool paired,loading;
  /// PCs whose signed heartbeat could not be verified: nothing from them is shown.
  final List<String> unverified;
  final int needs,running,online,total;
  static Color fillOf(BuildContext context,_Band state){
    final p=PyggColors.of(context);
    return switch(state){_Band.quiet=>p.quiet,_Band.running=>p.running,_Band.waiting=>p.waiting,_Band.offline=>p.offline};
  }
  @override
  Widget build(BuildContext context){
    final t=Theme.of(context).textTheme;
    final still=MediaQuery.of(context).disableAnimations;
    final fill=fillOf(context,state);
    final pcs='$online/$total ${total==1?'PC':'PCs'} online';
    final (headline,detail,pose)=!paired?('Not paired yet','Pair this phone to watch your agents.',MascotPose.mobile)
      :switch(state){
        _Band.offline=>(loading?'Connecting…':'Relay unreachable',loading?'Getting the latest from your relay.':'Showing nothing rather than old data.',loading?MascotPose.syncing:MascotPose.offline),
        _Band.waiting=>('$needs thing${needs==1?'':'s'} need${needs==1?'s':''} you','$running running · $pcs',MascotPose.waiting),
        _Band.running=>('$running session${running==1?'':'s'} running','Nothing needs you · $pcs',MascotPose.running),
        _Band.quiet=>unverified.isNotEmpty
          ?("Can't verify ${unverified.length==1?unverified.first:'${unverified.length} PCs'}",'Nothing it sent is shown · $pcs',MascotPose.error)
          :('All quiet','No session running · $pcs',MascotPose.welcome),
      };
    const white=Colors.white;
    return AnimatedContainer(duration:still?Duration.zero:const Duration(milliseconds:320),curve:Curves.easeOutCubic,
      decoration:BoxDecoration(color:fill,borderRadius:const BorderRadius.vertical(bottom:Radius.circular(28))),
      padding:EdgeInsets.only(top:MediaQuery.paddingOf(context).top),
      child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        SizedBox(height:56,child:Row(children:[
          const SizedBox(width:Gap.lg),
          Expanded(child:Text('Pygg Sync',style:t.titleLarge?.copyWith(color:white))),
          IconButton(tooltip:'Activity',onPressed:()=>context.push('/notifications'),icon:const Icon(Icons.history_rounded,color:white)),
          IconButton(tooltip:'Settings',onPressed:()=>context.push('/settings'),icon:const Icon(Icons.settings_outlined,color:white)),
          const SizedBox(width:Gap.xs),
        ])),
        Padding(padding:const EdgeInsets.fromLTRB(Gap.lg+4,Gap.xs,Gap.lg,Gap.xl),child:Row(crossAxisAlignment:CrossAxisAlignment.end,children:[
          Expanded(child:Semantics(liveRegion:true,child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            AnimatedSwitcher(duration:still?Duration.zero:const Duration(milliseconds:260),
              child:Text(headline,key:ValueKey(headline),style:t.headlineMedium?.copyWith(color:white,height:1.12))),
            const SizedBox(height:Gap.sm),
            Text(detail,style:t.bodyMedium?.copyWith(color:white.withValues(alpha:.95))),
          ]))),
          const SizedBox(width:Gap.sm),
          SyncMascot(pose,size:84),
        ])),
      ]));
  }
}

/// Unpaired first run: one card, three steps, one primary action.
class _PairHero extends ConsumerWidget {
  const _PairHero();
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    Widget step(int n,String text)=>Padding(padding:const EdgeInsets.only(top:Gap.md),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Container(width:22,height:22,alignment:Alignment.center,decoration:BoxDecoration(borderRadius:BorderRadius.circular(6),border:Border.all(color:c.outline)),
        child:Text('$n',style:mono(t.labelSmall)?.copyWith(color:c.onSurface))),
      const SizedBox(width:Gap.md),
      Expanded(child:Padding(padding:const EdgeInsets.only(top:1),child:Text(text,style:t.bodyMedium))),
    ]));
    return Panel(padding:const EdgeInsets.all(Gap.xl-Gap.xs),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      const Center(child:SyncMascot(MascotPose.mobile,size:110)),
      Text('Pair this phone',style:t.headlineSmall),
      const SizedBox(height:Gap.xs),
      Text('Watch your AI agents from here. Nothing is shown until this phone is paired with your relay.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
      step(1,'Open Pygg Sync on your PC.'),
      step(2,'Go to Phone and click Add a phone. Each phone or tablet scans its own QR.'),
      step(3,'Scan the QR. This phone connects and pairs in one go.'),
      const SizedBox(height:Gap.xl),
      FilledButton.icon(onPressed:()=>scanAnyQr(context,ref),icon:const Icon(Icons.qr_code_scanner),label:const Text('Scan the QR')),
      const SizedBox(height:Gap.xs),
      TextButton(onPressed:()=>context.push('/settings'),child:const Text('Enter a relay code instead')),
    ]));
  }
}

class _MachineRow extends StatelessWidget {
  const _MachineRow({required this.device});
  final Device device;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final tools=device.providers.entries.where((e)=>e.value).map((e)=>e.key=='claude-code'?'Claude Code':'Codex').join(' · ');
    return InkWell(onTap:()=>Navigator.of(context,rootNavigator:true).push(MaterialPageRoute<void>(builder:(_)=>DeviceDetailPage(deviceId:device.id))),child:Padding(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.md+2),child:Row(children:[
      Icon(Icons.computer_rounded,size:20,color:c.onSurfaceVariant),
      const SizedBox(width:Gap.md),
      Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Text(device.name,style:t.titleSmall),
        Text([platformLabel(device.platform),if(tools.isNotEmpty) tools].join(' · '),style:t.bodySmall?.copyWith(color:c.onSurfaceVariant),maxLines:1,overflow:TextOverflow.ellipsis),
        if(device.privacy=='unverified') Text("Can't verify this PC · nothing it sent is shown",style:t.bodySmall?.copyWith(color:c.error)),
      ])),
      StatusPill(device.online?'Online':'Offline',active:device.online),
    ])));
  }
}

/// The two newest events in plain words; the full feed is one tap away.
class _ActivityLog extends ConsumerWidget {
  const _ActivityLog();
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final config=ref.watch(configProvider);
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    if(config==null||!validRemoteConfig(config.url,config.token)){
      return Panel(child:Text('Activity history is available with an HTTPS relay.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)));
    }
    final log=ref.watch(activityProvider);
    final entries=(log.valueOrNull??const <ActivityEntry>[]).take(2).toList();
    return Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.xs),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      if(log.isLoading&&!log.hasValue) const Padding(padding:EdgeInsets.symmetric(vertical:Gap.md),child:LinearProgressIndicator()),
      if(log.hasError) Padding(padding:const EdgeInsets.symmetric(vertical:Gap.md),child:Text('Unable to load activity.',style:t.bodyMedium?.copyWith(color:c.error))),
      if(log.hasValue&&entries.isEmpty) Padding(padding:const EdgeInsets.symmetric(vertical:Gap.md),child:Text('No activity recorded yet.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))),
      for(final (i,e) in entries.indexed) activityEntryRow(context,e,last:i==entries.length-1),
    ]));
  }
}
