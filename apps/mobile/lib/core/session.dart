import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'activity.dart';
import 'connection.dart';
import 'e2ee/pinned_pcs.dart' show pinnedPcsProvider;
import 'models.dart';
import 'push.dart';
import 'state.dart';

/// Why this phone was signed out, shown on Home and in Settings until the
/// user dismisses it. Kept in storage so a sign-out that happened in the
/// background is explained on the next start.
final signedOutNoticeProvider=StateProvider<String?>((_)=>null);

const signedOutNoticeKey='pygg_signed_out_notice_v1';
const signedOutGeneric='Signed out by your server. Ask to be added again from the Pygg Sync desktop app on your PC.';
String signedOutFrom(String pc)=>'This phone was removed from $pc. Ask to be added again from Pygg Sync on $pc.';

/// Signs this phone out of [config]'s relay after the relay refused its login:
/// forgets the saved connection and the cached state. The phone's own E2EE
/// keys and its pinned PCs stay: one PC removing this phone must not drop the
/// others (a pin only checks a PC's key; each PC's own list of trusted phones
/// says whether it still takes commands from here, and Home asks to pair again
/// with the ones that do not).
Future<void> clearSignedOut(RelayConfig config,{FlutterSecureStorage storage=const FlutterSecureStorage(),required String notice})async{
  final vault=ConnectionVault(storage:storage);
  // Only the connection that was refused: never one saved after it.
  try{
    final saved=await vault.restore();
    if(saved!=null&&saved.url==config.url&&saved.token==config.token)await vault.clear();
  }catch(_){}
  try{await storage.delete(key:PushService.markerKey);}catch(_){}
  try{await storage.write(key:signedOutNoticeKey,value:notice);}catch(_){}
}

/// GET /v1/devices with [config]; the HTTP status, or null when the relay
/// could not be reached.
Future<int?> relayStatus(RelayConfig config,{http.Client? client})async{
  final owned=client==null,c=client??http.Client();
  try{
    final req=http.Request('GET',Uri.parse(config.url).replace(path:'/v1/devices'))
      ..followRedirects=false..headers['Authorization']='Bearer ${config.token}';
    final res=await c.send(req).timeout(const Duration(seconds:8));
    unawaited(res.stream.drain<void>().catchError((Object _){}));
    return res.statusCode;
  }catch(_){return null;}
  finally{if(owned)c.close();}
}

/// A `signed_out` push is only a hint (anyone who could reach this phone's
/// push token could send one): sign out only once the relay itself refuses
/// the login. The relay sends the push just before it deletes the login, so
/// ask a few times.
Future<bool> confirmSignedOut(RelayConfig config,{http.Client? client,Duration wait=const Duration(seconds:2),int tries=4})async{
  for(var i=0;i<tries;i++){
    if(await relayStatus(config,client:client)==401)return true;
    if(i<tries-1)await Future<void>.delayed(wait);
  }
  return false;
}

class SessionController{
  SessionController(this.ref);
  final Ref ref;
  bool _signingOut=false;

  /// After a 401 for [config]: sign out, unless the user already moved to
  /// another connection.
  Future<void> signedOut(RelayConfig config,{List<Device> devices=const []})async{
    final current=ref.read(configProvider);
    if(_signingOut||current==null||current.url!=config.url||current.token!=config.token)return;
    _signingOut=true;
    try{
      final pcs={for(final d in devices) d.name};
      final notice=pcs.length==1?signedOutFrom(pcs.first):signedOutGeneric;
      await clearSignedOut(config,storage:ref.read(vaultProvider).storage,notice:notice);
      ref.read(configProvider.notifier).state=null;
      ref.read(rememberedProvider.notifier).state=false;
      ref.read(storageWarningProvider.notifier).state=null;
      ref.read(signedOutNoticeProvider.notifier).state=notice;
      ref.invalidate(pinnedPcsProvider);
      ref.invalidate(activityProvider);
      ref.invalidate(pushInfoProvider);
    }finally{_signingOut=false;}
  }

  /// A `signed_out` push arrived while the app runs.
  Future<void> pushSaysSignedOut()async{
    final config=ref.read(configProvider);
    if(config==null)return;
    if(await confirmSignedOut(config))await signedOut(config,devices:ref.read(devicesProvider).valueOrNull??const []);
  }

  Future<void> dismissNotice()async{
    ref.read(signedOutNoticeProvider.notifier).state=null;
    try{await ref.read(vaultProvider).storage.delete(key:signedOutNoticeKey);}catch(_){}
  }

  /// Makes [next] the phone's connection, saved on the phone (a new
  /// connection is remembered: see Settings), replacing any previous one.
  Future<void> adopt(RelayConfig next)async{
    final previous=ref.read(configProvider);
    if(previous!=null&&(previous.url!=next.url||previous.token!=next.token)){
      try{await ref.read(pushServiceProvider).detach(previous);}catch(_){}
    }
    var saved=false;
    if(validRemoteConfig(next.url,next.token)){
      try{await ref.read(vaultProvider).save(next);saved=true;}
      catch(_){ref.read(storageWarningProvider.notifier).state='Secure storage update failed. Connection kept in memory; connect again after the app restarts.';}
    }
    if(saved)ref.read(storageWarningProvider.notifier).state=null;
    ref.read(rememberedProvider.notifier).state=saved;
    ref.read(configProvider.notifier).state=next;
    await dismissNotice();
  }
}
final sessionProvider=Provider<SessionController>((ref)=>SessionController(ref));

/// `POST {origin}/v1/pairing/claim` (tests replace it).
final viewerClaimProvider=Provider<Future<RelayConfig> Function(String origin,String code)>((_)=>(o,c)=>claimViewer(o,c));

/// Shows a notification from the app itself (a push that arrived while it is
/// open), with the Pygg mascot as the large icon. Android only; elsewhere and
/// in tests it does nothing.
const _notify=MethodChannel('vn.inviv.pyggsync/notify');

/// The phone's maker and model ("Google Pixel 8"), a better default name on
/// the PC than "Android phone" when several phones are added. Null when the
/// platform does not say (tests, iOS for now).
const _device=MethodChannel('vn.inviv.pyggsync/device');
Future<String?> phoneModelName()async{
  try{
    final n=(await _device.invokeMethod<String>('name'))?.trim();
    if(n==null||n.isEmpty)return null;
    final clean=n.replaceAll(RegExp(r'[\x00-\x1f\x7f]'),'');
    return clean.length>64?clean.substring(0,64):clean;
  }catch(_){return null;}
}
Future<void> showAppNotification({required String title,required String body,String pose='waiting'})async{
  try{await _notify.invokeMethod<void>('show',{'title':title,'body':body,'pose':pose});}catch(_){}
}
