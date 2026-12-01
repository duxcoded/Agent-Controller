import 'package:flutter/material.dart';
import '../../core/models.dart';
import '../../shared/components.dart';
import 'observed_session_detail.dart';

/// Short status word shared by cards, filters and the detail header.
String sessionStatusWord(ObservedSession s)=>s.waiting?'Needs you':!s.observed&&(s.status=='unknown'||s.freshness=='stale')?'Not confirmed':s.label;

/// One agent session: project as the title, the agent as a small badge, the
/// PC, and a status word on the right. What it is doing now sits below.
/// Sessions that need you get an orange tint so they read first.
class ObservedSessionCard extends StatelessWidget {
  const ObservedSessionCard({super.key,required this.device,required this.session});
  final Device device;
  final ObservedSession session;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final muted=t.bodySmall?.copyWith(color:c.onSurfaceVariant);
    final running=session.observed&&session.status=='running';
    final failed=session.observed&&['failed','interrupted','rate_limited'].contains(session.status);
    final approval=device.approvalFor(session.key);
    final needsYou=session.waiting||approval!=null;
    final tone=needsYou||session.resumable?c.tertiary:running?c.primary:failed?c.error:c.secondary;
    final fromPhone=device.managed.any((m)=>m.sessionKey==session.key);
    final waitingWhy=approval!=null?(approval.isQuestion?'Claude is asking you a question':'Needs your approval · ${approval.tool}'):session.status=='waiting_approval'?'Asking for permission':session.status=='waiting_input'?'Waiting for your reply':null;
    return Panel(padding:EdgeInsets.zero,accent:needsYou?c.tertiary:null,child:InkWell(
      onTap:()=>Navigator.of(context,rootNavigator:true).push(MaterialPageRoute<void>(builder:(_)=>ObservedSessionDetailPage(deviceId:device.id,sessionKey:session.key))),
      child:Padding(padding:const EdgeInsets.fromLTRB(Gap.lg,Gap.md+2,Gap.lg,Gap.md+2),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Row(children:[
              Flexible(child:Text(session.title,style:t.titleMedium,maxLines:1,overflow:TextOverflow.ellipsis)),
              if(fromPhone)...[const SizedBox(width:Gap.sm),_Tag('From phone')],
            ]),
            const SizedBox(height:Gap.xs),
            Row(children:[
              AgentBadge(provider:session.provider,label:session.providerLabel),
              const SizedBox(width:Gap.sm),
              Flexible(child:Text(device.name,style:muted,maxLines:1,overflow:TextOverflow.ellipsis)),
            ]),
          ])),
          const SizedBox(width:Gap.sm),
          StatusPill(sessionStatusWord(session),active:running,color:tone,live:running),
        ]),
        if(session.activityLabel!=null) Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Row(children:[
          Icon(Icons.bolt_rounded,size:15,color:c.tertiary),const SizedBox(width:4),
          Text('Using ',style:t.bodyMedium),
          Flexible(child:Text(toolName(session.activity!),style:mono(t.bodyMedium)?.copyWith(color:c.primary),overflow:TextOverflow.ellipsis)),
        ])),
        if(session.lastReply!=null) Padding(padding:const EdgeInsets.only(top:Gap.xs),child:Text(plainPreview(session.lastReply!),maxLines:1,overflow:TextOverflow.ellipsis,style:muted)),
        if(waitingWhy!=null&&needsYou) Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Text(waitingWhy,style:t.bodyMedium?.copyWith(color:c.tertiary,fontWeight:FontWeight.w700))),
        if(session.resumable) Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Text(ObservedSession.resumeHint,style:t.bodyMedium?.copyWith(color:c.tertiary,fontWeight:FontWeight.w700))),
        if(session.settled) Padding(padding:const EdgeInsets.only(top:Gap.xs),child:Text('Last active ${clockTime(session.lastObservedAt)}',style:muted))
        else if(!session.observed) Padding(padding:const EdgeInsets.only(top:Gap.xs),child:Text('Last seen ${clockTime(session.lastObservedAt)} · not reported since',style:muted)),
        if(!session.settled&&!running) Padding(padding:const EdgeInsets.only(top:Gap.xs),child:Text('Observed: ${formatTimestamp(session.lastObservedAt)}',style:muted)),
        if(session.freshness=='stale') Text('Stale · last known: ${session.lastKnownStatus.replaceAll('_',' ')}',style:muted),
      ]))));
  }
}

class _Tag extends StatelessWidget {
  const _Tag(this.text);
  final String text;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    return Container(padding:const EdgeInsets.symmetric(horizontal:6,vertical:1),decoration:BoxDecoration(borderRadius:BorderRadius.circular(6),border:Border.all(color:c.outlineVariant)),
      child:Text(text,style:TextStyle(fontSize:11,fontWeight:FontWeight.w700,color:c.onSurfaceVariant)));
  }
}

/// A one-line preview of a Markdown reply: no **bold**, `code` or link
/// markup, no list or heading markers, whitespace collapsed.
String plainPreview(String markdown){
  var t=markdown;
  t=t.replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]*\)'),(m)=>m[1]!);
  t=t.replaceAll(RegExp(r'(\*\*|__|`+|~~)'),'');
  t=t.replaceAll(RegExp(r'^\s*(#{1,6}\s+|[-*+]\s+|>\s?)',multiLine:true),'');
  return t.replaceAll(RegExp(r'\s+'),' ').trim();
}
