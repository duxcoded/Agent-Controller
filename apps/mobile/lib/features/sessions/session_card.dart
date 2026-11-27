import 'package:flutter/material.dart';
import '../../core/models.dart';
import '../../shared/components.dart';
import 'preview_interactions.dart';
import 'session_detail.dart';

String previewStatus(SessionPreview session,PreviewInteraction? interaction)=>interaction?.decision==null?session.status:'Reviewed';

class SessionCard extends StatelessWidget {
  const SessionCard({super.key,required this.session,this.interaction});
  final SessionPreview session;
  final PreviewInteraction? interaction;
  @override
  Widget build(BuildContext context){
    final status=previewStatus(session,interaction);
    final colors=Theme.of(context).colorScheme;
    return Panel(child:InkWell(
      borderRadius:BorderRadius.circular(12),
      onTap:()=>Navigator.of(context,rootNavigator:true).push(MaterialPageRoute<void>(builder:(_)=>SessionDetailPage(session:session))),
      child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Row(children:[
          Container(width:38,height:38,decoration:BoxDecoration(color:colors.primaryContainer,borderRadius:BorderRadius.circular(11)),child:Icon(session.provider=='Claude Code'?Icons.auto_awesome:Icons.terminal,color:colors.onPrimaryContainer)),
          const SizedBox(width:10),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(session.provider,style:const TextStyle(fontWeight:FontWeight.w700)),Text(session.project,style:Theme.of(context).textTheme.bodySmall)])),
          StatusPill(status,active:status=='Running'),
        ]),
        const SizedBox(height:12),Text(session.task,style:Theme.of(context).textTheme.titleMedium),
        const SizedBox(height:6),Row(children:[Expanded(child:Text(status=='Reviewed'?'Reviewed locally · sample':session.elapsed,style:Theme.of(context).textTheme.bodySmall)),const Icon(Icons.chevron_right)]),
      ]),
    ));
  }
}
