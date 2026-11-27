import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../core/models.dart';
import '../core/state.dart';
import '../core/theme.dart';
import 'components.dart';

class NavItem {
  const NavItem(this.icon,this.selectedIcon,this.label);
  final IconData icon,selectedIcon;
  final String label;
}

/// The four places. Settings opens from the gear on Home (and sits at the
/// foot of the rail on wide screens); new work starts from the + button.
const navItems=[
  NavItem(Icons.home_outlined,Icons.home_rounded,'Home'),
  NavItem(Icons.forum_outlined,Icons.forum_rounded,'Sessions'),
  NavItem(Icons.folder_outlined,Icons.folder_rounded,'Projects'),
  NavItem(Icons.speed_outlined,Icons.speed_rounded,'Usage'),
];

/// Agents currently waiting on the user, from fresh relay observations only.
final waitingCountProvider=Provider<int>((ref){
  if(ref.watch(configProvider)==null)return 0;
  final devices=ref.watch(devicesProvider).valueOrNull??const <Device>[];
  return devices.fold(0,(n,d)=>n+d.sessions.where((s)=>s.waiting).length);
});

/// Sessions observed running right now (fresh observations only).
final runningCountProvider=Provider<int>((ref){
  if(ref.watch(configProvider)==null)return 0;
  final devices=ref.watch(devicesProvider).valueOrNull??const <Device>[];
  return devices.fold(0,(n,d)=>n+d.sessions.where((s)=>s.observed&&s.status=='running').length);
});

String _semantic(NavItem item,int waiting,int running)=>
  item.label=='Home'&&waiting>0?'Home, $waiting waiting on you'
  :item.label=='Sessions'&&running>0?'Sessions, $running running'
  :item.label;

/// Orange count on Home when something needs you; green dot on Sessions
/// while a session runs.
Widget? _mark(BuildContext context,NavItem item,int waiting,int running,Color ring){
  final c=Theme.of(context).colorScheme;
  if(item.label=='Home'&&waiting>0){
    return Container(constraints:const BoxConstraints(minWidth:16),height:16,padding:const EdgeInsets.symmetric(horizontal:4),alignment:Alignment.center,
      decoration:BoxDecoration(color:c.tertiary,borderRadius:BorderRadius.circular(8),border:Border.all(color:ring,width:2)),
      child:Text(waiting>9?'9+':'$waiting',style:const TextStyle(fontSize:9.5,height:1,fontWeight:FontWeight.w800,color:Colors.white)));
  }
  if(item.label=='Sessions'&&running>0){
    return Container(width:10,height:10,decoration:BoxDecoration(color:c.primary,shape:BoxShape.circle,border:Border.all(color:ring,width:2)));
  }
  return null;
}

/// Floating light capsule: icons only, the open tab is an ink pill with its
/// name. The round + beside it starts a new session.
class SyncNavBar extends ConsumerWidget {
  const SyncNavBar({super.key,required this.index,required this.onSelect,this.onCreate,this.labelsOnly=false});
  final int index;
  /// Landscape phones: words only, no icons, so the bar stays short and clean.
  final bool labelsOnly;
  final ValueChanged<int> onSelect;
  final VoidCallback? onCreate;
  static const double height=50;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final p=PyggColors.of(context);
    final waiting=ref.watch(waitingCountProvider);
    final running=ref.watch(runningCountProvider);
    final shadow=[BoxShadow(color:Colors.black.withValues(alpha:Theme.of(context).brightness==Brightness.dark ? 0.55 : 0.16),blurRadius:22,offset:const Offset(0,8),spreadRadius:-10)];
    final deco=BoxDecoration(color:p.navBackground,borderRadius:BorderRadius.circular(height/2),border:Border.all(color:p.navBorder),boxShadow:shadow);
    return Row(mainAxisSize:MainAxisSize.min,children:[
      Container(height:height,padding:const EdgeInsets.all(3),decoration:deco,child:Row(mainAxisSize:MainAxisSize.min,children:[
        for(final (i,item) in navItems.indexed) _CapsuleButton(item:item,selected:i==index,labelOnly:labelsOnly,mark:_mark(context,item,waiting,running,i==index?p.navSelected:p.navBackground),
          semantic:_semantic(item,waiting,running),onTap:()=>onSelect(i)),
      ])),
      if(onCreate!=null)...[
        const SizedBox(width:12),
        Semantics(button:true,label:'New session',excludeSemantics:true,child:Material(color:p.navBackground,shape:CircleBorder(side:BorderSide(color:p.navBorder)),
          elevation:0,shadowColor:Colors.transparent,
          child:InkWell(customBorder:const CircleBorder(),onTap:onCreate,child:DecoratedBox(decoration:BoxDecoration(shape:BoxShape.circle,boxShadow:shadow),
            child:SizedBox.square(dimension:height,child:Icon(Icons.add_rounded,size:24,color:Theme.of(context).colorScheme.onSurface)))))),
      ],
    ]);
  }
}

class _CapsuleButton extends StatelessWidget {
  const _CapsuleButton({required this.item,required this.selected,required this.onTap,required this.semantic,this.mark,this.labelOnly=false});
  final NavItem item;
  final bool selected,labelOnly;
  final VoidCallback onTap;
  final String semantic;
  final Widget? mark;
  @override
  Widget build(BuildContext context){
    final p=PyggColors.of(context);
    final c=Theme.of(context).colorScheme;
    final still=MediaQuery.of(context).disableAnimations;
    final fg=selected?p.onNavSelected:c.onSurfaceVariant;
    return Semantics(button:true,selected:selected,label:semantic,excludeSemantics:true,child:GestureDetector(behavior:HitTestBehavior.opaque,onTap:onTap,
      child:AnimatedContainer(duration:still?Duration.zero:const Duration(milliseconds:220),curve:Curves.easeOutCubic,
        height:44,constraints:const BoxConstraints(minWidth:46),padding:EdgeInsets.symmetric(horizontal:selected||labelOnly?14:0),
        decoration:BoxDecoration(color:selected?p.navSelected:Colors.transparent,borderRadius:BorderRadius.circular(22)),
        child:labelOnly
          ?Row(mainAxisSize:MainAxisSize.min,children:[
              Text(item.label,style:TextStyle(fontSize:13,fontWeight:selected?FontWeight.w800:FontWeight.w600,color:fg,height:1)),
              if(mark!=null)...[const SizedBox(width:5),mark!],
            ])
          :Row(mainAxisSize:MainAxisSize.min,mainAxisAlignment:MainAxisAlignment.center,children:[
          Stack(clipBehavior:Clip.none,children:[
            Icon(selected?item.selectedIcon:item.icon,size:20,color:fg),
            if(mark!=null) Positioned(top:-5,left:12,child:mark!),
          ]),
          if(selected)...[const SizedBox(width:6),Text(item.label,style:TextStyle(fontSize:13,fontWeight:FontWeight.w800,color:fg,height:1))],
        ]))));
  }
}

/// Vertical capsule for landscape phones and tablets. `extended` shows names
/// beside every icon, plus the overall state and the PCs at the foot.
class SyncRail extends ConsumerWidget {
  const SyncRail({super.key,required this.index,required this.onSelect,required this.onCreate,required this.onSettings,this.extended=false,this.compact=false});
  final int index;
  final ValueChanged<int> onSelect;
  final VoidCallback onCreate,onSettings;
  final bool extended,compact;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final p=PyggColors.of(context);
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final waiting=ref.watch(waitingCountProvider);
    final running=ref.watch(runningCountProvider);
    final deco=BoxDecoration(color:p.navBackground,borderRadius:BorderRadius.circular(extended?26:28),border:Border.all(color:p.navBorder));
    if(extended){
      final devices=ref.watch(configProvider)==null?const <Device>[]:(ref.watch(devicesProvider).valueOrNull??const <Device>[]);
      Widget row(NavItem item,bool selected,VoidCallback onTap,{String? count,Color? countColor,String? semantic})=>Semantics(button:true,selected:selected,label:semantic??item.label,excludeSemantics:true,
        child:GestureDetector(behavior:HitTestBehavior.opaque,onTap:onTap,child:Container(height:44,margin:const EdgeInsets.only(bottom:2),padding:const EdgeInsets.symmetric(horizontal:14),
          decoration:BoxDecoration(color:selected?p.navSelected:Colors.transparent,borderRadius:BorderRadius.circular(22)),
          child:Row(children:[
            Icon(selected?item.selectedIcon:item.icon,size:20,color:selected?p.onNavSelected:c.onSurfaceVariant),
            const SizedBox(width:12),
            Expanded(child:Text(item.label,style:t.bodyMedium?.copyWith(fontWeight:selected?FontWeight.w800:FontWeight.w600,color:selected?p.onNavSelected:c.onSurfaceVariant))),
            if(count!=null) Container(constraints:const BoxConstraints(minWidth:20),height:20,padding:const EdgeInsets.symmetric(horizontal:6),alignment:Alignment.center,
              decoration:BoxDecoration(color:countColor,borderRadius:BorderRadius.circular(10)),
              child:Text(count,style:TextStyle(fontSize:11.5,fontWeight:FontWeight.w800,color:countColor==c.tertiary?Colors.white:selected?p.onNavSelected:c.primary))),
          ]))));
      return Container(width:212,decoration:deco,padding:const EdgeInsets.fromLTRB(10,14,10,10),child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Padding(padding:const EdgeInsets.fromLTRB(6,0,6,12),child:Row(children:[
          SyncMascot(waiting>0?MascotPose.waiting:running>0?MascotPose.running:MascotPose.welcome,size:38,animated:false),
          const SizedBox(width:10),
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text('Pygg Sync',style:t.titleSmall?.copyWith(fontWeight:FontWeight.w800)),
            Text(waiting>0?'$waiting need${waiting==1?'s':''} you':running>0?'$running running':'All quiet',
              style:t.labelMedium?.copyWith(color:waiting>0?c.tertiary:running>0?c.primary:c.onSurfaceVariant,fontWeight:FontWeight.w700)),
          ])),
        ])),
        Semantics(button:true,label:'New session',excludeSemantics:true,child:GestureDetector(onTap:onCreate,child:Container(height:44,margin:const EdgeInsets.only(bottom:12),
          padding:const EdgeInsets.symmetric(horizontal:14),decoration:BoxDecoration(borderRadius:BorderRadius.circular(22),border:Border.all(color:p.navBorder)),
          child:Row(children:[Icon(Icons.add_rounded,size:20,color:c.onSurface),const SizedBox(width:10),Flexible(child:Text('New session',style:t.labelLarge,maxLines:1,overflow:TextOverflow.ellipsis))])))),
        for(final (i,item) in navItems.indexed) row(item,i==index,()=>onSelect(i),
          count:item.label=='Home'&&waiting>0?'$waiting':item.label=='Sessions'&&running>0?'$running':null,
          countColor:item.label=='Home'?c.tertiary:c.primary.withValues(alpha:.14),semantic:_semantic(item,waiting,running)),
        const Spacer(),
        row(const NavItem(Icons.settings_outlined,Icons.settings_rounded,'Settings'),false,onSettings),
        if(devices.isNotEmpty) Container(padding:const EdgeInsets.fromLTRB(8,10,8,2),decoration:BoxDecoration(border:Border(top:BorderSide(color:p.navBorder))),
          child:Column(children:[for(final d in devices.take(3)) Padding(padding:const EdgeInsets.symmetric(vertical:2),child:Row(children:[
            StatusDot(color:d.online?c.primary:c.onSurfaceVariant,size:7),const SizedBox(width:8),
            Expanded(child:Text('${d.name} · ${d.online?'online':'offline'}',style:t.labelMedium?.copyWith(color:c.onSurfaceVariant),overflow:TextOverflow.ellipsis)),
          ]))])),
      ]));
    }
    final itemH=compact?40.0:46.0;
    Widget button(NavItem item,bool selected,VoidCallback onTap,{Widget? mark,String? semantic})=>Semantics(button:true,selected:selected,label:semantic??item.label,excludeSemantics:true,
      child:GestureDetector(behavior:HitTestBehavior.opaque,onTap:onTap,child:Container(width:44,height:selected?itemH+14:itemH,margin:const EdgeInsets.only(bottom:2),
        decoration:BoxDecoration(color:selected?p.navSelected:Colors.transparent,borderRadius:BorderRadius.circular(22)),
        child:Column(mainAxisAlignment:MainAxisAlignment.center,children:[
          Stack(clipBehavior:Clip.none,children:[
            Icon(selected?item.selectedIcon:item.icon,size:20,color:selected?p.onNavSelected:c.onSurfaceVariant),
            if(mark!=null) Positioned(top:-5,left:12,child:mark),
          ]),
          if(selected)...[const SizedBox(height:3),Text(item.label,maxLines:1,overflow:TextOverflow.clip,style:TextStyle(fontSize:9.5,fontWeight:FontWeight.w800,color:p.onNavSelected,height:1))],
        ]))));
    return Container(width:54,decoration:deco,padding:const EdgeInsets.all(4),child:Column(children:[
      Semantics(button:true,label:'New session',excludeSemantics:true,child:Material(color:p.navBackground,shape:CircleBorder(side:BorderSide(color:p.navBorder)),
        child:InkWell(customBorder:const CircleBorder(),onTap:onCreate,child:SizedBox.square(dimension:44,child:Icon(Icons.add_rounded,color:c.onSurface))))),
      SizedBox(height:compact?4:8),
      for(final (i,item) in navItems.indexed) button(item,i==index,()=>onSelect(i),
        mark:_mark(context,item,waiting,running,i==index?p.navSelected:p.navBackground),semantic:_semantic(item,waiting,running)),
      const Spacer(),
      button(const NavItem(Icons.settings_outlined,Icons.settings_rounded,'Settings'),false,onSettings),
    ]));
  }
}
