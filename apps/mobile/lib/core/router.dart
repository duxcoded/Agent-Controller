import '../features/desk/desk_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../features/overview/overview.dart';
import '../features/sessions/sessions.dart';
import '../features/sessions/new_session.dart';
import '../features/tasks/tasks.dart';
import '../features/usage/usage.dart';
import '../features/settings/settings.dart';
import '../features/devices/devices.dart';
import '../features/notifications/notifications.dart';
import '../features/onboarding/onboarding.dart';
import '../features/projects/projects.dart';
import '../features/ssh/terminal/quick_connect_page.dart';
import '../features/ssh/hosts/ssh_home_page.dart';
import '../features/ssh/hosts/host_edit_page.dart';
import '../features/ssh/hosts/host_detail_page.dart';
import '../features/ssh/hosts/logs_page.dart';
import '../features/ssh/hosts/keychain_page.dart';
import '../features/ssh/hosts/known_hosts_page.dart';
import '../shared/nav_bar.dart';

final routerProvider = Provider<GoRouter>((ref) {
  final router=GoRouter(initialLocation:'/',routes:[
    GoRoute(path:'/settings',builder:(_,__)=>const SettingsPage()),
    GoRoute(path:'/tasks',builder:(_,__)=>const TasksPage()),
    GoRoute(path:'/devices',builder:(_,__)=>const DevicesPage()),
    GoRoute(path:'/desk/:id',builder:(_,state)=>DeskPage(deviceId:state.pathParameters['id']!)),
    GoRoute(path:'/notifications',builder:(_,__)=>const NotificationsPage()),
    GoRoute(path:'/onboarding',builder:(_,__)=>const OnboardingPage()),
    GoRoute(path:'/ssh',builder:(_,__)=>const SshHomePage(),routes:[
      GoRoute(path:'quick',builder:(_,__)=>const QuickConnectPage()),
      GoRoute(path:'keys',builder:(_,__)=>const KeychainPage()),
      GoRoute(path:'known-hosts',builder:(_,__)=>const KnownHostsPage()),
      GoRoute(path:'host/new',builder:(_,__)=>const HostEditPage()),
      GoRoute(path:'host/:id',builder:(_,state)=>HostDetailPage(hostId:state.pathParameters['id']!),routes:[
        GoRoute(path:'edit',builder:(_,state)=>HostEditPage(hostId:state.pathParameters['id'])),
        GoRoute(path:'logs',builder:(_,state)=>LogsPage(hostId:state.pathParameters['id']!,initialTab:state.uri.queryParameters['tab']=='history'?1:0)),
      ]),
    ]),
    StatefulShellRoute.indexedStack(
      builder:(context,state,shell)=>SyncShell(shell:shell),
      branches:[
        StatefulShellBranch(routes:[GoRoute(path:'/',builder:(_,__)=>const OverviewPage())]),
        StatefulShellBranch(routes:[GoRoute(path:'/sessions',builder:(_,__)=>const SessionsPage())]),
        StatefulShellBranch(routes:[GoRoute(path:'/projects',builder:(_,__)=>const ProjectsPage())]),
        StatefulShellBranch(routes:[GoRoute(path:'/usage',builder:(_,__)=>const UsagePage())]),
      ],
    ),
  ]);
  ref.onDispose(router.dispose);
  return router;
});

/// Navigation that changes shape with the screen: a floating capsule on
/// phones held upright, a vertical rail in landscape and on tablets, and a
/// rail with names on wide tablets. On landscape phones the rail slides away
/// while you scroll down and comes back on scroll up or from the menu button.
class SyncShell extends ConsumerStatefulWidget {
  const SyncShell({super.key,required this.shell});
  final StatefulNavigationShell shell;
  @override
  ConsumerState<SyncShell> createState()=>_SyncShellState();
}

class _SyncShellState extends ConsumerState<SyncShell> {
  bool hidden=false;
  void select(int i){HapticFeedback.selectionClick();setState(()=>hidden=false);widget.shell.goBranch(i,initialLocation:i==widget.shell.currentIndex);}
  void create(){HapticFeedback.selectionClick();showNewSession(context,ref);}
  void settings(){context.push('/settings');}
  bool _onScroll(ScrollUpdateNotification n){
    if(n.metrics.axis!=Axis.vertical||n.dragDetails==null)return false;
    final d=n.scrollDelta??0;
    if(d>4&&!hidden&&n.metrics.pixels>24){setState(()=>hidden=true);}
    else if(d< -4&&hidden){setState(()=>hidden=false);}
    return false;
  }
  @override
  Widget build(BuildContext context)=>LayoutBuilder(builder:(context,box){
    final media=MediaQuery.of(context);
    final still=media.disableAnimations;
    final dur=still?Duration.zero:const Duration(milliseconds:240);
    final c=Theme.of(context).colorScheme;
    final shortScreen=box.maxHeight<520;
    final wide=box.maxWidth>=1100&&!shortScreen;
    final rail=wide||box.maxWidth>=600;
    final index=widget.shell.currentIndex;
    // Landscape phone: a short floating bar of words (no icons), hidden while
    // scrolling down so the little height there is for content.
    if(shortScreen){
      const lift=SyncNavBar.height+18;
      final show=!hidden;
      return Scaffold(body:NotificationListener<ScrollUpdateNotification>(onNotification:_onScroll,child:Stack(children:[
        MediaQuery(data:media.copyWith(padding:media.padding.copyWith(bottom:media.padding.bottom+(show?lift:0))),child:widget.shell),
        AnimatedPositioned(duration:dur,curve:Curves.easeOutCubic,left:0,right:0,bottom:show?media.padding.bottom+10:-lift-20,
          child:Center(child:SyncNavBar(index:index,onSelect:select,onCreate:create,labelsOnly:true))),
      ])));
    }
    if(rail){
      final canHide=shortScreen;
      final show=!canHide||!hidden;
      final railWidth=wide?212.0:54.0;
      final left=media.padding.left+10;
      final inset=show?left+railWidth+10:media.padding.left;
      return Scaffold(body:NotificationListener<ScrollUpdateNotification>(onNotification:canHide?_onScroll:null,child:Stack(children:[
        AnimatedPadding(duration:dur,curve:Curves.easeOutCubic,padding:EdgeInsets.only(left:inset),
          child:MediaQuery.removePadding(context:context,removeLeft:true,child:widget.shell)),
        AnimatedPositioned(duration:dur,curve:Curves.easeOutCubic,left:show?left:-railWidth-20,top:media.padding.top+8,bottom:media.padding.bottom+8,
          child:SyncRail(index:index,onSelect:select,onCreate:create,onSettings:settings,extended:wide,compact:shortScreen)),
        if(canHide) Positioned(left:left+4,bottom:media.padding.bottom+14,child:AnimatedScale(duration:dur,scale:hidden?1:0,
          child:_MenuButton(onTap:()=>setState(()=>hidden=false)))),
      ])));
    }
    // Upright phone: content scrolls under a fade, the capsule floats above.
    const lift=SyncNavBar.height+22;
    return Scaffold(body:Stack(children:[
      MediaQuery(data:media.copyWith(padding:media.padding.copyWith(bottom:media.padding.bottom+lift)),child:widget.shell),
      Positioned(left:0,right:0,bottom:0,height:media.padding.bottom+lift+36,child:IgnorePointer(child:DecoratedBox(decoration:BoxDecoration(
        gradient:LinearGradient(begin:Alignment.bottomCenter,end:Alignment.topCenter,stops:const [0,.55,1],
          colors:[c.surface,c.surface.withValues(alpha:.92),c.surface.withValues(alpha:0)]))))),
      Positioned(left:0,right:0,bottom:media.padding.bottom+14,child:Center(child:SyncNavBar(index:index,onSelect:select,onCreate:create))),
    ]));
  });
}

class _MenuButton extends ConsumerWidget {
  const _MenuButton({required this.onTap});
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final c=Theme.of(context).colorScheme;
    final waiting=ref.watch(waitingCountProvider);
    return Semantics(button:true,label:waiting>0?'Show menu, $waiting waiting on you':'Show menu',excludeSemantics:true,child:Material(color:c.surfaceContainer,shape:CircleBorder(side:BorderSide(color:c.outlineVariant)),elevation:2,
      child:InkWell(customBorder:const CircleBorder(),onTap:onTap,child:SizedBox.square(dimension:46,child:Stack(clipBehavior:Clip.none,alignment:Alignment.center,children:[
        Icon(Icons.menu_rounded,color:c.onSurface),
        if(waiting>0) Positioned(top:-2,right:-2,child:Container(constraints:const BoxConstraints(minWidth:18),height:18,alignment:Alignment.center,padding:const EdgeInsets.symmetric(horizontal:4),
          decoration:BoxDecoration(color:c.tertiary,borderRadius:BorderRadius.circular(9)),
          child:Text(waiting>9?'9+':'$waiting',style:const TextStyle(fontSize:10,fontWeight:FontWeight.w800,color:Colors.white)))),
      ])))));
  }
}
