import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/state.dart';
import '../../core/activity.dart';
import '../../core/push.dart';
import '../sessions/observed_session_detail.dart';
import '../../shared/components.dart';

const attentionStatuses={'waiting_approval','waiting_input','failed','interrupted','rate_limited'};

/// Reported activity entry that needs the user: waiting, failed or limited.
bool needsAttention(ActivityEntry e)=>(e.kind=='session_observed'&&attentionStatuses.contains(e.status))||(e.kind=='device_offline'&&(e.active??0)>0)||(e.kind=='check_finished'&&e.ok==false);

/// Plain-English line for one activity entry.
String activityHeadline(ActivityEntry e)=>switch(e.kind){
  'device_first_seen'=>'PC reported for the first time',
  'device_reconnected'=>'PC came back online',
  'device_offline'=>'PC went offline',
  'approval_decided'||'away_changed'||'command_sent'||'command_finished'||'check_finished'||'session_continued'=>e.title,
  'session_observed'=>switch(e.status){
    'waiting_approval'=>'Asking for permission',
    'waiting_input'=>'Waiting for your reply',
    'running'=>'Started working',
    'idle'=>'Went idle',
    'completed'=>'Finished',
    'failed'=>'Failed',
    'interrupted'=>'Was interrupted',
    'rate_limited'=>'Hit a rate limit',
    'discovered'=>'Session found',
    'starting'=>'Starting',
    _=>'Session updated',
  },
  _=>'Activity reported',
};

/// Day heading: Today, Yesterday or the date.
String dayLabel(DateTime t,{DateTime? now}){
  final n=(now??DateTime.now()).toLocal(),l=t.toLocal();
  final d=DateTime(l.year,l.month,l.day),today=DateTime(n.year,n.month,n.day);
  final diff=today.difference(d).inDays;
  if(diff==0)return 'Today';
  if(diff==1)return 'Yesterday';
  String two(int v)=>v.toString().padLeft(2,'0');
  return '${l.year}-${two(l.month)}-${two(l.day)}';
}

const _samples=[
  ('approval','Asking for permission','Codex · DEV-PC','4 min ago'),
  ('completed','Finished','Claude Code · DEV-PC','18 min ago'),
  ('device','PC came back online','DEV-PC','30 min ago'),
];

class NotificationsPage extends ConsumerStatefulWidget {
  const NotificationsPage({super.key});
  @override
  ConsumerState<NotificationsPage> createState()=>_NotificationsPageState();
}
class _NotificationsPageState extends ConsumerState<NotificationsPage> {
  bool attentionOnly=false;
  @override
  void initState(){
    super.initState();
    // The feed may be cached from earlier: fetch it again whenever the screen opens.
    WidgetsBinding.instance.addPostFrameCallback((_){if(mounted)ref.invalidate(activityProvider);});
  }
  @override
  Widget build(BuildContext context) {
    final preview=ref.watch(previewProvider);
    final config=ref.watch(configProvider);
    final remoteOk=config!=null&&validRemoteConfig(config.url,config.token);
    final activity=ref.watch(activityProvider);
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final all=activity.valueOrNull??const <ActivityEntry>[];
    final attention=all.where(needsAttention).length;
    final shown=attentionOnly?all.where(needsAttention).toList():all;
    return PageFrame(title:'Activity',subtitle:'',
      actions:[IconButton(tooltip:'Refresh',onPressed:remoteOk&&!activity.isLoading?(){HapticFeedback.lightImpact();ref.invalidate(activityProvider);}:null,icon:const Icon(Icons.refresh_rounded))],
      onRefresh:()async{if(remoteOk){try{ref.invalidate(activityProvider);await ref.read(activityProvider.future);}catch(_){}}},
      children:[
        const _PushStatus(),
        if(!remoteOk) const EmptyPanel(icon:Icons.notifications_none_rounded,title:'No activity feed connected',message:'Connect to a self-hosted HTTPS relay in Settings to see what your agents reported.'),
        if(remoteOk)...[
          if(activity.isLoading&&!activity.hasValue)const Center(child:Padding(padding:EdgeInsets.all(Gap.xl),child:CircularProgressIndicator())),
          if(activity.hasError)EmptyPanel(icon:Icons.cloud_off_rounded,title:'Activity unavailable',message:'Check your connection or update the relay.',action:OutlinedButton(onPressed:()=>ref.invalidate(activityProvider),child:const Text('Retry'))),
          if(!activity.hasError&&activity.hasValue)...[
            if(all.isNotEmpty) SizedBox(height:48,child:ListView(scrollDirection:Axis.horizontal,clipBehavior:Clip.none,children:[
              Padding(padding:const EdgeInsets.only(right:Gap.sm),child:FilterChip(showCheckmark:false,selected:!attentionOnly,label:Text('All · ${all.length}'),
                onSelected:(_){HapticFeedback.selectionClick();setState(()=>attentionOnly=false);})),
              FilterChip(showCheckmark:false,selected:attentionOnly,label:Text('Alerts · $attention'),
                onSelected:(_){HapticFeedback.selectionClick();setState(()=>attentionOnly=true);}),
            ])),
            if(all.isEmpty) const EmptyPanel(icon:Icons.history_rounded,title:'No activity recorded',message:'State changes your agents report will appear here.'),
            if(all.isNotEmpty&&shown.isEmpty) const EmptyPanel(icon:Icons.done_all_rounded,title:'No alerts',message:'No waiting, failed or rate-limited reports in this feed.'),
            ..._grouped(context,shown),
            if(all.isNotEmpty) Padding(padding:const EdgeInsets.only(top:Gap.sm,bottom:Gap.xl),child:Text('Latest reports from the relay, not a complete log.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
          ],
        ],
        if(preview)...[
          const SectionLabel('Design preview'),
          const PreviewNotice(),
          const SizedBox(height:Gap.md),
          Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.xs),child:Column(children:[
            for(final (i,n) in _samples.indexed) ActivityRow(
              tone:n.$1=='approval'?c.tertiary:n.$1=='completed'?c.primary:c.onSurfaceVariant,
              icon:n.$1=='device'?Icons.computer_rounded:null,
              title:n.$2,subtitle:n.$3,time:n.$4,unread:!ref.watch(previewReadProvider).contains(n.$1),last:i==_samples.length-1,
              onTap:(){ref.read(previewReadProvider.notifier).state={...ref.read(previewReadProvider),n.$1};if(n.$1=='device'){context.push('/devices');}else{context.go('/sessions');}}),
          ])),
        ],
      ]);
  }

  List<Widget> _grouped(BuildContext context,List<ActivityEntry> events){
    final out=<Widget>[];
    String? day;var group=<ActivityEntry>[];
    void flush(){
      if(group.isEmpty)return;
      final items=group;
      out..add(SectionLabel(day!))..add(EnterStagger(index:out.length~/2,child:Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.xs),child:Column(children:[
        for(final (i,e) in items.indexed) activityEntryRow(context,e,last:i==items.length-1),
      ]))));
      group=[];
    }
    for(final e in events){
      final d=dayLabel(e.receivedAt);
      if(d!=day){flush();day=d;}
      group.add(e);
    }
    flush();
    return out;
  }
}

/// One activity entry as a feed row; tapping opens its session or the PCs.
Widget activityEntryRow(BuildContext context,ActivityEntry e,{required bool last}){
  final c=Theme.of(context).colorScheme;
  return ActivityRow(
    tone:e.kind=='check_finished'?(e.ok==false?c.error:c.primary):e.kind=='device_offline'?((e.active??0)>0?c.tertiary:c.onSurfaceVariant):switch(e.status){'waiting_approval'||'waiting_input'=>c.tertiary,'failed'||'interrupted'||'rate_limited'=>c.error,'running'=>c.primary,'idle'||'completed'=>c.secondary,_=>c.onSurfaceVariant},
    icon:e.kind=='session_observed'?null:e.kind=='check_finished'?Icons.science_outlined:Icons.computer_rounded,
    title:activityHeadline(e),
    subtitle:e.kind=='device_offline'&&(e.active??0)>0
        ?'${e.deviceName} · ${e.active} agent${e.active==1?' was':'s were'} active'
        :[if(e.provider!=null)_providerLabel(e.provider!),e.deviceName].join(' · '),
    time:clockTime(e.receivedAt),last:last,
    onTap:()=>e.sessionKey==null?context.push('/devices'):Navigator.of(context,rootNavigator:true).push(MaterialPageRoute<void>(builder:(_)=>ObservedSessionDetailPage(deviceId:e.deviceId,sessionKey:e.sessionKey!))),
  );
}

String _providerLabel(String p)=>const {'claude-code':'Claude Code','codex':'Codex','cursor':'Cursor','github-copilot':'GitHub Copilot','gemini-cli':'Gemini CLI','opencode':'OpenCode','qwen-code':'Qwen Code','droid':'Factory Droid','grok':'Grok','qoder':'Qoder','kimi':'Kimi Code','kilo-code':'Kilo Code','pi':'Pi','amp':'Amp','aider':'Aider','goose':'Goose','augment':'Augment','junie':'Junie','kiro':'Kiro'}[p]??p;

/// Whether push alerts reach this phone, with a way to change it.
class _PushStatus extends ConsumerWidget {
  const _PushStatus();
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final config=ref.watch(configProvider);
    final info=ref.watch(pushInfoProvider);
    final p=info.valueOrNull;
    final (label,detail,on)=!pushPlatformSupported?('Unavailable','Push works on Android and iOS only.',false)
      :config==null||!remote(config)?('Off','Needs a remembered HTTPS relay connection.',false)
      :info.isLoading&&p==null?('Checking…','',false)
      :info.hasError?('Unknown','Could not read push status from the relay.',false)
      :p!.registered&&p.localOptIn?('On','Alerts when an agent waits on you, fails or hits a limit.',true)
      :p.available?('Off','Turn on in Settings to get alerts on this phone.',false)
      :('Off on relay','The relay does not have push enabled.',false);
    return Panel(padding:EdgeInsets.zero,child:InkWell(onTap:()=>context.push('/settings'),child:Padding(padding:const EdgeInsets.all(Gap.lg),child:Row(children:[
      IconBadge(icon:on?Icons.notifications_active_rounded:Icons.notifications_off_outlined,size:40,color:on?c.primary:c.onSurfaceVariant),
      const SizedBox(width:Gap.md),
      Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Wrap(spacing:Gap.sm,runSpacing:Gap.xs,crossAxisAlignment:WrapCrossAlignment.center,children:[
          Text('Push alerts',style:t.titleSmall),
          StatusPill(label,active:on),
        ]),
        if(detail.isNotEmpty)...[const SizedBox(height:Gap.xs),Text(detail,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))],
      ])),
      Icon(Icons.chevron_right_rounded,color:c.onSurfaceVariant),
    ]))));
  }
}

/// One feed line: status dot (or PC icon), what happened, where, and when.
class ActivityRow extends StatelessWidget {
  const ActivityRow({required this.tone,required this.title,required this.subtitle,required this.time,required this.onTap,this.icon,this.unread=false,this.last=false});
  final Color tone;
  final IconData? icon;
  final String title,subtitle,time;
  final VoidCallback onTap;
  final bool unread,last;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return InkWell(onTap:onTap,child:DecoratedBox(
      decoration:BoxDecoration(border:last?null:Border(bottom:BorderSide(color:c.outlineVariant))),
      child:Padding(padding:const EdgeInsets.symmetric(vertical:Gap.md),child:Row(children:[
        SizedBox(width:20,child:Center(child:icon!=null?Icon(icon,size:16,color:tone):StatusDot(color:tone))),
        const SizedBox(width:Gap.md),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(title,style:t.bodyMedium?.copyWith(fontWeight:unread?FontWeight.w700:FontWeight.w600,color:tone==c.tertiary||tone==c.error?tone:c.onSurface)),
          Text(subtitle,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant),maxLines:1,overflow:TextOverflow.ellipsis),
        ])),
        const SizedBox(width:Gap.sm),
        Text(time,style:mono(t.labelSmall)?.copyWith(color:c.onSurfaceVariant)),
      ]))));
  }
}
