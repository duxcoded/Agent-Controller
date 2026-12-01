import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/models.dart';
import '../../core/version.dart';
import '../../core/state.dart';
import '../../core/connection.dart';
import '../../core/pairing_qr.dart';
import 'pairing_scanner.dart';
import 'push_settings.dart';
import '../../core/push.dart';
import '../../shared/components.dart';
import '../tasks/preview_queue.dart';
import '../sessions/preview_interactions.dart';
import '../../shared/camera_permission.dart';
import '../../core/e2ee/pairing.dart';
import 'dart:async';
import '../devices/secure_pairing.dart' show openScannedFaceToFace;
import '../../core/session.dart';
import 'scan_any.dart' show SignedOutNotice;
import '../../core/home_widget_sync.dart' show AddWidgetTile;

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});
  @override
  ConsumerState<SettingsPage> createState()=>_SettingsPageState();
}
class _SettingsPageState extends ConsumerState<SettingsPage> {
  late final TextEditingController url,token;
  // One-time pairing is the normal path on a phone; viewer tokens are for admins.
  bool pairing=true,busy=false,remember=false;
  @override
  void initState() {
    super.initState();
    final config=ref.read(configProvider);
    url=TextEditingController(text:config?.url??'');
    token=TextEditingController();
    // A new connection is remembered unless the user turns it off: an unsaved
    // one is gone after any restart, including an app update.
    remember=config==null?true:ref.read(rememberedProvider);
  }
  @override
  void dispose(){url.dispose();token.dispose();super.dispose();}
  void notice(String message){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(message)));}
  Future<void> scan()async{
    if(busy)return;
    if(!await ensureCameraPermission(context,purpose:'To connect, this phone reads the QR that Pygg Sync shows on your PC (Phone › Add a phone), or a pairing QR from your relay administrator.'))return;
    if(!mounted)return;
    final scanned=await Navigator.of(context,rootNavigator:true).push<Object>(MaterialPageRoute(builder:(_)=>const PairingScannerPage()));
    if(!mounted||scanned==null)return;
    if(scanned is PairOffer){await openScannedFaceToFace(context,ref,scanned);return;}
    if(scanned is! PairingQr)return; // "Enter code manually instead": the form is right here.
    final value=scanned;
    setState((){pairing=true;url.text=value.origin;token.text=value.code;});
    notice('Review the relay address, then tap Pair phone. No request sent.');
  }
  Future<void> connect() async{
    if(busy)return;
    final origin=url.text.trim(),secret=token.text.trim();
    if(pairing?(!validHttpsOrigin(origin)||!validSecret(secret)):!validRelayConfig(origin,secret)){
      notice('Enter a trusted HTTPS origin and valid code or viewer token. Local HTTP is debug-only.');return;
    }
    final vault=ref.read(vaultProvider);
    final configState=ref.read(configProvider.notifier);
    final rememberState=ref.read(rememberedProvider.notifier);
    final warning=ref.read(storageWarningProvider.notifier);
    setState(()=>busy=true);
    FocusScope.of(context).unfocus();
    try{
      final next=pairing?await claimViewer(origin,secret):RelayConfig(origin,secret);
      if(!mounted)return;
      // Keep the previous record if the new pairing fails. Storage errors
      // must not silently claim that a new connection has been saved.
      final save=remember&&validRemoteConfig(next.url,next.token);
      final previous=ref.read(configProvider);
      if(previous!=null&&(!save||connectionFingerprint(previous)!=connectionFingerprint(next))){
        try{await ref.read(pushServiceProvider).detach(previous);}
        catch(_){notice('Previous push registration may remain active. Ask its administrator to revoke it.');}
      }
      if(!mounted)return;
      try{
        if(save){await vault.save(next);}else{await vault.clear();}
      }catch(_){
        if(mounted){warning.state='Secure storage update failed. Connection kept in memory; previous saved credential may remain.';rememberState.state=false;configState.state=next;token.clear();}
        return;
      }
      if(!mounted)return;
      warning.state=null;rememberState.state=save;configState.state=next;
      token.clear();unawaited(ref.read(sessionProvider).dismissNotice());notice('Connection configured. Checking relay…');
    }on PairingException catch(e){notice(e.message);}
    catch(_){notice('Unable to configure connection.');}
    finally{if(mounted)setState(()=>busy=false);}
  }
  Future<void> disconnect()async{
    if(busy)return;
    final vault=ref.read(vaultProvider),warning=ref.read(storageWarningProvider.notifier);
    setState(()=>busy=true);
    try{await ref.read(pushServiceProvider).detach(ref.read(configProvider));}
    catch(_){notice('Push removal could not be confirmed. Ask the administrator to revoke this viewer.');}
    if(!mounted)return;
    ref.read(configProvider.notifier).state=null;ref.read(rememberedProvider.notifier).state=false;token.clear();
    try{await vault.clear();if(mounted)warning.state=null;}
    catch(_){if(mounted)warning.state='Disconnected in memory, but secure deletion failed. A saved credential may return after restart; retry clearing it.';}
    finally{if(mounted)setState((){busy=false;remember=true;});}
  }
  @override
  Widget build(BuildContext context) {
    final config=ref.watch(configProvider);
    final result=ref.watch(devicesProvider);
    final preview=ref.watch(previewProvider);
    final theme=ref.watch(themeModeProvider);
    final storageWarning=ref.watch(storageWarningProvider);
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final mobile=!kIsWeb&&(defaultTargetPlatform==TargetPlatform.android||defaultTargetPlatform==TargetPlatform.iOS);
    final form=Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
      if(mobile)...[
        FilledButton.tonalIcon(onPressed:busy?null:scan,icon:const Icon(Icons.qr_code_scanner),label:const Text('Scan pairing QR')),
        Padding(padding:const EdgeInsets.symmetric(vertical:Gap.lg),child:Row(children:[
          const Expanded(child:Divider()),
          Padding(padding:const EdgeInsets.symmetric(horizontal:Gap.md),child:Text('or enter it manually',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
          const Expanded(child:Divider()),
        ])),
      ],
      SegmentedButton<bool>(
        segments:const [ButtonSegment(value:true,label:Text('Pairing code'),icon:Icon(Icons.pin_outlined)),ButtonSegment(value:false,label:Text('Viewer token'),icon:Icon(Icons.key_outlined))],
        selected:{pairing},showSelectedIcon:false,
        onSelectionChanged:busy?null:(v)=>setState((){pairing=v.first;token.clear();})),
      const SizedBox(height:Gap.lg),
      TextField(enabled:!busy,controller:url,keyboardType:TextInputType.url,autocorrect:false,enableSuggestions:false,decoration:InputDecoration(labelText:'Relay URL',hintText:'https://relay.example.com',prefixIcon:const Icon(Icons.dns_outlined),helperText:kDebugMode?'Debug builds also accept http://10.0.2.2:8787 (emulator) with a debug token.':null,helperMaxLines:2)),
      const SizedBox(height:Gap.md),
      TextField(enabled:!busy,controller:token,obscureText:true,autocorrect:false,enableSuggestions:false,decoration:InputDecoration(labelText:pairing?'One-time pairing code':kDebugMode?'Viewer token (or debug token)':'Viewer token',prefixIcon:Icon(pairing?Icons.pin_outlined:Icons.key_outlined),helperText:pairing?'Codes expire after 5 minutes and can be used once.':'Viewer credential from your relay administrator.',helperMaxLines:2)),
      const SizedBox(height:Gap.sm),
      SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('Remember on this phone'),subtitle:Text(remember?'Stays connected after the app restarts or updates. Saves HTTPS credentials only.':'Not saved: after the app restarts or updates you will need to connect again.'),value:remember,onChanged:busy?null:(value)=>setState(()=>remember=value)),
      const SizedBox(height:Gap.sm),
      FilledButton(onPressed:busy?null:connect,child:busy
        ?Row(mainAxisSize:MainAxisSize.min,children:[SizedBox(width:18,height:18,child:CircularProgressIndicator(strokeWidth:2,color:c.onSurfaceVariant)),const SizedBox(width:Gap.md),const Text('Working…')])
        :Text(pairing?'Pair phone':'Connect')),
    ]);
    return PageFrame(title:'Settings',subtitle:'',children:[
      const SectionLabel('Connection'),
      const SignedOutNotice(),
      if(storageWarning!=null) Panel(color:c.tertiaryContainer,child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Row(crossAxisAlignment:CrossAxisAlignment.start,children:[Icon(Icons.warning_amber_rounded,color:c.onTertiaryContainer),const SizedBox(width:Gap.md),Expanded(child:Text(storageWarning,style:TextStyle(color:c.onTertiaryContainer)))]),
        const SizedBox(height:Gap.sm),
        TextButton(onPressed:busy?null:disconnect,child:const Text('Clear saved connection')),
      ])),
      if(config!=null)...[
        _ConnectionCard(origin:config.url,saved:ref.watch(rememberedProvider),loading:result.isLoading&&!result.hasValue&&!result.hasError,failed:result.hasError,busy:busy,onDisconnect:disconnect),
        // Pairing with a PC: the desktop's Phone › Add a phone says "Settings › Scan pairing QR".
        if(mobile) Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
          Text('Pair with a PC',style:t.titleSmall?.copyWith(fontWeight:FontWeight.w700)),
          const SizedBox(height:Gap.xs),
          Text('In Pygg Sync on the PC, open Phone and click Add a phone, then scan the QR it shows.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
          const SizedBox(height:Gap.md),
          FilledButton.tonalIcon(onPressed:busy?null:scan,icon:const Icon(Icons.qr_code_scanner),label:const Text('Scan pairing QR')),
        ])),
        Panel(padding:EdgeInsets.zero,child:Theme(data:Theme.of(context).copyWith(dividerColor:Colors.transparent),child:ExpansionTile(
          tilePadding:const EdgeInsets.symmetric(horizontal:Gap.xl-Gap.xs),childrenPadding:const EdgeInsets.fromLTRB(Gap.xl-Gap.xs,0,Gap.xl-Gap.xs,Gap.xl-Gap.xs),
          leading:const Icon(Icons.swap_horiz_rounded),title:const Text('Change connection'),subtitle:const Text('Pair with another relay or enter a token'),
          children:[form]))),
      ]else Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Text('Pair with your relay',style:t.titleMedium?.copyWith(fontWeight:FontWeight.w700)),
        const SizedBox(height:Gap.xs),
        Text('Scan the QR from Phone › Add a phone in Pygg Sync on your PC: it connects and pairs this phone in one go. Or use a code from your relay administrator, or a viewer token.',style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
        const SizedBox(height:Gap.lg),
        form,
      ])),
      if(pushPlatformSupported&&config!=null&&validRemoteConfig(config.url,config.token))...[
        const SectionLabel('Notifications'),
        PushSettings(key:ValueKey(connectionFingerprint(config)),connection:config,connectionBusy:busy),
      ],
      const SectionLabel('More'),
      Panel(child:Column(children:[
        ListTile(contentPadding:EdgeInsets.zero,leading:const Icon(Icons.play_circle_outline_rounded),title:const Text('Started from this phone'),subtitle:const Text('Sessions you ran and folder queues'),trailing:const Icon(Icons.chevron_right),onTap:()=>context.push('/tasks')),
        const Divider(height:1),
        ListTile(contentPadding:EdgeInsets.zero,leading:const Icon(Icons.devices_outlined),title:const Text('PCs'),trailing:const Icon(Icons.chevron_right),onTap:()=>context.push('/devices')),
        const Divider(height:1),
        ListTile(contentPadding:EdgeInsets.zero,leading:const Icon(Icons.history_rounded),title:const Text('Activity'),trailing:const Icon(Icons.chevron_right),onTap:()=>context.push('/notifications')),
        const Divider(height:1),
        ListTile(contentPadding:EdgeInsets.zero,leading:const Icon(Icons.help_outline),title:const Text('Getting started'),trailing:const Icon(Icons.chevron_right),onTap:()=>context.push('/onboarding')),
        const AddWidgetTile(divider:true),
      ])),
      const SectionLabel('Appearance'),
      Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.stretch,children:[
        Text('Theme',style:t.titleSmall),const SizedBox(height:Gap.md),
        SegmentedButton<ThemeMode>(
          segments:const [ButtonSegment(value:ThemeMode.system,label:Text('System'),icon:Icon(Icons.brightness_auto_outlined)),ButtonSegment(value:ThemeMode.light,label:Text('Light'),icon:Icon(Icons.light_mode_outlined)),ButtonSegment(value:ThemeMode.dark,label:Text('Dark'),icon:Icon(Icons.dark_mode_outlined))],
          selected:{theme},showSelectedIcon:false,onSelectionChanged:(v)=>ref.read(themeModeProvider.notifier).state=v.first),
      ])),
      if(kDebugMode) const SectionLabel('Development'),
      if(kDebugMode) Panel(child:SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('Design preview'),subtitle:const Text('Show labeled sample sessions, tasks and usage. Does not affect device data.'),value:preview,onChanged:(value){ref.read(previewProvider.notifier).state=value;ref.read(previewReadProvider.notifier).state={};ref.read(previewQueueProvider.notifier).reset();ref.read(previewInteractionsProvider.notifier).reset();})),
      Padding(padding:const EdgeInsets.only(top:Gap.sm),child:Text('Pygg Sync · $appVersion',textAlign:TextAlign.center,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
    ]);
  }
}

/// Current connection at a glance: which relay, whether it is saved, whether
/// it answers, and the one destructive action.
class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({required this.origin,required this.saved,required this.loading,required this.failed,required this.busy,required this.onDisconnect});
  final String origin;
  final bool saved,loading,failed,busy;
  final VoidCallback onDisconnect;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final host=Uri.tryParse(origin)?.host;
    final ok=!loading&&!failed;
    return Panel(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Row(children:[
        IconBadge(icon:failed?Icons.link_off_rounded:Icons.link_rounded,color:failed?c.error:null),
        const SizedBox(width:Gap.md),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(host==null||host.isEmpty?origin:host,style:t.titleSmall?.copyWith(fontWeight:FontWeight.w700),maxLines:1,overflow:TextOverflow.ellipsis),
          Text(saved?'Saved on this phone':'Not saved: connect again after the app restarts or updates',style:t.bodySmall?.copyWith(color:saved?c.onSurfaceVariant:c.tertiary)),
        ])),
      ]),
      const SizedBox(height:Gap.md),
      AnimatedSwitcher(duration:MediaQuery.of(context).disableAnimations?Duration.zero:const Duration(milliseconds:220),
        child:StatusPill(loading?'Checking relay…':failed?'Unreachable':'Relay connected',key:ValueKey('$loading$failed'),active:ok,live:ok,color:failed?c.error:null)),
      if(failed)...[const SizedBox(height:Gap.md),Text('Connection failed. Check relay URL, certificate and viewer credential.',style:t.bodyMedium?.copyWith(color:c.error))],
      const SizedBox(height:Gap.md),
      SelectableText('Connected origin: $origin',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
      const SizedBox(height:Gap.sm),
      TextButton.icon(onPressed:busy?null:onDisconnect,style:TextButton.styleFrom(foregroundColor:c.error,padding:const EdgeInsets.symmetric(horizontal:Gap.sm)),icon:const Icon(Icons.logout_rounded),label:const Text('Disconnect and forget')),
    ]));
  }
}
