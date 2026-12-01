import 'dart:async';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:home_widget/home_widget.dart';
import 'core/router.dart';
import 'core/theme.dart';
import 'core/state.dart';
import 'core/push.dart';
import 'core/activity.dart';
import 'core/session.dart';
import 'core/home_widget_sync.dart';

class PyggSyncApp extends ConsumerStatefulWidget {
  const PyggSyncApp({super.key});
  @override
  ConsumerState<PyggSyncApp> createState()=>_PyggSyncAppState();
}
class _PyggSyncAppState extends ConsumerState<PyggSyncApp> with WidgetsBindingObserver {
  Timer? _poll;
  StreamSubscription<RemoteMessage>? _opened,_received;
  StreamSubscription<Uri?>? _widgetTaps;
  bool _foreground=true;
  @override
  void initState(){
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _foreground=WidgetsBinding.instance.lifecycleState==null||WidgetsBinding.instance.lifecycleState==AppLifecycleState.resumed;
    ref.listenManual(configProvider,(_,next){if(next!=null&&_foreground){_startPolling();}else{_poll?.cancel();_poll=null;}},fireImmediately:true);
    // The relay refused this phone's login: the PC that added it removed it,
    // or the relay revoked it. Sign out instead of retrying forever.
    ref.listenManual(devicesProvider,(_,next){
      if(next.error case RelayUnauthorized(:final config)){unawaited(ref.read(sessionProvider).signedOut(config,devices:next.valueOrNull??const []));}
    });
    ref.listenManual(activityProvider,(_,next){
      if(next.error case RelayUnauthorized(:final config)){unawaited(ref.read(sessionProvider).signedOut(config,devices:ref.read(devicesProvider).valueOrNull??const []));}
    });
    if(_foreground&&ref.read(configProvider)!=null){unawaited(ref.read(pushServiceProvider).resume().catchError((Object _){}));}
    unawaited(_wireNotificationTaps());
    // Home-screen widgets: keep their snapshot current, and open the page a
    // widget card was tapped on.
    ref.read(homeWidgetSyncProvider);
    unawaited(_wireWidgetTaps());
  }
  Future<void> _wireWidgetTaps()async{
    if(!HomeWidgetSync.supported)return;
    void open(Uri? uri){
      if(uri==null||!mounted)return;
      ref.read(routerProvider).go(widgetRoute(uri));
      if(ref.read(configProvider)!=null)ref.invalidate(devicesProvider);
    }
    try{
      open(await HomeWidget.initiallyLaunchedFromHomeWidget());
      _widgetTaps=HomeWidget.widgetClicked.listen(open);
    }catch(_){}
  }
  // Tapping an attention push opens Home, where pending approvals sit at the
  // top. Pushes carry no data payload, so there is no deeper target. Builds
  // without Firebase config skip this silently.
  Future<void> _wireNotificationTaps()async{
    if(!pushPlatformSupported)return;
    try{
      if(Firebase.apps.isEmpty)await Firebase.initializeApp();
      void open(RemoteMessage _){
        if(!mounted)return;
        ref.read(routerProvider).go('/');
        if(ref.read(configProvider)!=null)ref.invalidate(devicesProvider);
      }
      final initial=await FirebaseMessaging.instance.getInitialMessage();
      if(initial!=null)open(initial);
      _opened=FirebaseMessaging.onMessageOpenedApp.listen(open);
      // While the app is open Android does not show pushes, so show them here
      // with the mascot; a signed_out push also signs out once the relay
      // confirms it.
      _received=FirebaseMessaging.onMessage.listen((m){
        final signedOut=m.data['kind']=='signed_out';
        final n=m.notification;
        if(n!=null)unawaited(showAppNotification(title:n.title??'Pygg Sync',body:n.body??'',pose:signedOut?'offline':'waiting'));
        if(signedOut&&mounted)unawaited(ref.read(sessionProvider).pushSaysSignedOut());
      });
    }catch(_){}
  }
  void _refresh(){
    if(!mounted||ref.read(configProvider)==null||ref.read(devicesProvider).isLoading)return;
    ref.invalidate(devicesProvider);
  }
  void _startPolling(){
    _poll?.cancel();
    _poll=Timer.periodic(const Duration(seconds:5),(_)=>_refresh());
  }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state){
    _foreground=state==AppLifecycleState.resumed;
    if(_foreground&&ref.read(configProvider)!=null){_refresh();_startPolling();ref.invalidate(activityProvider);unawaited(ref.read(pushServiceProvider).resume().catchError((Object _){}));}
    else{_poll?.cancel();_poll=null;}
  }
  @override
  void dispose(){_poll?.cancel();_opened?.cancel();_received?.cancel();_widgetTaps?.cancel();WidgetsBinding.instance.removeObserver(this);super.dispose();}
  @override
  Widget build(BuildContext context)=>MaterialApp.router(
    title:'Pygg Sync',debugShowCheckedModeBanner:false,
    theme:syncTheme(Brightness.light),darkTheme:syncTheme(Brightness.dark),
    themeMode:ref.watch(themeModeProvider),routerConfig:ref.watch(routerProvider),
  );
}
