import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/models.dart';
import '../../core/push.dart';
import '../../core/state.dart';
import '../../shared/components.dart';

class PushSettings extends ConsumerStatefulWidget{
  const PushSettings({super.key,required this.connection,required this.connectionBusy});
  final RelayConfig connection;
  final bool connectionBusy;
  @override
  ConsumerState<PushSettings> createState()=>_PushSettingsState();
}
class _PushSettingsState extends ConsumerState<PushSettings>{
  bool busy=false;
  String? message;
  Future<void> change(bool enabled)async{
    if(busy||widget.connectionBusy)return;
    final c=widget.connection,service=ref.read(pushServiceProvider);
    setState(()=>busy=true);
    try{
      if(enabled){await service.enable(c);}else{await service.disable(c);}
      if(mounted)setState(()=>message=enabled?'Registered. Delivery still depends on your relay and device settings.':'Notification registration removed.');
    }on PushFailure catch(e){if(mounted)setState(()=>message=e.message);}
    catch(e){if(mounted)setState(()=>message=noPlayServices(e)?'This phone has no Google Play services, so push alerts cannot work here.':'Could not update notifications. Check platform setup and relay.');}
    finally{if(mounted){ref.invalidate(pushInfoProvider);setState(()=>busy=false);}}
  }
  @override
  Widget build(BuildContext context){
    final info=ref.watch(pushInfoProvider),remembered=ref.watch(rememberedProvider);
    final value=info.valueOrNull;
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final muted=t.bodyMedium?.copyWith(color:c.onSurfaceVariant);
    return Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
        IconBadge(icon:value?.registered==true?Icons.notifications_active_outlined:Icons.notifications_none_rounded),
        const SizedBox(width:Gap.md),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text('Push alerts',style:t.titleSmall?.copyWith(fontWeight:FontWeight.w700)),
          const SizedBox(height:Gap.xs),
          Text('A short alert when an agent needs you. Only a generic message is sent; details stay in the app.',style:muted),
        ])),
      ]),
      const SizedBox(height:Gap.md),
      if(info.isLoading)const Padding(padding:EdgeInsets.symmetric(vertical:Gap.sm),child:LinearProgressIndicator()),
      if(info.hasError)Text('Unable to check notification registration.',style:t.bodyMedium?.copyWith(color:c.error)),
      if(value!=null)...[
        StatusPillRow(label:value.registered?'On for this phone':value.available?'Available on this relay':'Unavailable on this relay',active:value.available),
        if(!value.available)Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Text('Ask your relay administrator and pair with a one-time code.',style:muted)),
        if(value.registered&&value.expiresAt!=null)Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Text('Registration renews by ${_date(value.expiresAt)}.',style:muted)),
        if(!remembered)Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Text('Remember this connection to enable notifications.',style:muted)),
        const SizedBox(height:Gap.md),
        if(value.available&&remembered&&!value.localOptIn)FilledButton(onPressed:busy||widget.connectionBusy?null:()=>change(true),child:const Text('Enable notifications')),
        if(value.localOptIn||value.registered)OutlinedButton(onPressed:busy||widget.connectionBusy?null:()=>change(false),child:const Text('Disable notifications')),
      ],
      if(info.hasError||value?.registered!=true) Align(alignment:Alignment.centerLeft,child:TextButton.icon(onPressed:busy||widget.connectionBusy?null:()=>ref.invalidate(pushInfoProvider),icon:const Icon(Icons.refresh_rounded),label:const Text('Check again'))),
      if(message!=null)Text(message!,style:muted),
    ]));
  }
}

String _date(DateTime? d){
  if(d==null)return '';
  const m=['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
  return '${d.day} ${m[d.month-1]}';
}
