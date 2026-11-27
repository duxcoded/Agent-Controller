import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'activity.dart';
import 'models.dart';
import 'state.dart';

bool get pushPlatformSupported=>!kIsWeb&&(defaultTargetPlatform==TargetPlatform.android||defaultTargetPlatform==TargetPlatform.iOS);
bool remote(RelayConfig? c)=>c!=null&&validRemoteConfig(c.url,c.token);
String connectionFingerprint(RelayConfig c)=>sha256.convert(utf8.encode(jsonEncode([Uri.parse(c.url).origin,c.token]))).toString();

class PushInfo {
  const PushInfo({this.available=false,this.registered=false,this.localOptIn=false,this.expiresAt});
  final bool available,registered,localOptIn;
  final DateTime? expiresAt;
}
class PushFailure implements Exception {
  const PushFailure(this.message);
  final String message;
}
class PushApi{
  const PushApi();
  Future<Map<String,dynamic>> request(RelayConfig config,String method,{String? token,http.Client? client})async{
    if(!remote(config))throw const PushFailure('Push requires a trusted HTTPS connection.');
    final owned=client==null,c=client??http.Client();
    try{
      final req=http.Request(method,Uri.parse(config.url).replace(path:'/v1/push'))
        ..followRedirects=false..headers['Authorization']='Bearer ${config.token}';
      if(token!=null){req.headers['Content-Type']='application/json';req.body=jsonEncode({'token':token});}
      return await (()async{
        final response=await c.send(req);
        if(method=='DELETE'&&[401,403,404].contains(response.statusCode))return <String,dynamic>{'registered':false};
        if(method=='GET'&&[403,404].contains(response.statusCode))return <String,dynamic>{'enabled':false,'registered':false};
        if(response.statusCode!=200)throw const PushFailure('Push registration unavailable. Check pairing and relay configuration.');
        final bytes=BytesBuilder(copy:false);
        await for(final chunk in response.stream){
          if(bytes.length+chunk.length>4096)throw const PushFailure('Invalid push response.');
          bytes.add(chunk);
        }
        final body=jsonDecode(utf8.decode(bytes.takeBytes()));
        if(body is! Map<String,dynamic>||body['registered'] is! bool)throw const PushFailure('Invalid push response.');
        return body;
      })().timeout(const Duration(seconds:8),onTimeout:(){
        if(owned)c.close();throw const PushFailure('Push request timed out.');
      });
    }on PushFailure{rethrow;}
    catch(_){throw const PushFailure('Unable to reach the notification service.');}
    finally{if(owned)c.close();}
  }
}

class PushService{
  PushService(this.ref,{this.api=const PushApi(),this.storage=const FlutterSecureStorage()});
  final Ref ref;
  final PushApi api;
  final FlutterSecureStorage storage;
  static const markerKey='pygg_sync_push_opt_in_v1';
  Future<void> _tail=Future.value();
  StreamSubscription<String>? _tokenRefresh;
  StreamSubscription<RemoteMessage>? _messages;
  bool _disposed=false;
  Future<void> _serialize(Future<void> Function() fn){
    final next=_tail.then((_)async{if(!_disposed)await fn();});
    _tail=next.then<void>((_){},onError:(Object _,StackTrace __){});
    return next;
  }
  Future<bool> optedIn(RelayConfig c)async=>await storage.read(key:markerKey)==connectionFingerprint(c);
  bool _current(RelayConfig c){
    if(_disposed)return false;
    final current=ref.read(configProvider);
    return current!=null&&connectionFingerprint(current)==connectionFingerprint(c)&&ref.read(rememberedProvider);
  }
  Future<FirebaseMessaging> _messaging()async{
    if(!pushPlatformSupported)throw const PushFailure('Push is supported on Android and iOS.');
    // Builds without a platform Firebase config (the default) fail here; report it
    // instead of surfacing a raw platform exception.
    try{if(Firebase.apps.isEmpty)await Firebase.initializeApp();}
    catch(_){throw const PushFailure('Push is not configured in this build. No Firebase project is set up for this app.');}
    final m=FirebaseMessaging.instance;
    // Explicit getToken only. Native projects must also disable auto-init.
    await m.setAutoInitEnabled(false);
    return m;
  }
  Future<PushInfo> info(RelayConfig c)async{
    if(!pushPlatformSupported||!remote(c))return const PushInfo();
    final data=await api.request(c,'GET');
    return PushInfo(available:data['enabled']==true,registered:data['registered']==true,localOptIn:await optedIn(c),
      expiresAt:data['expiresAt'] is int?DateTime.fromMillisecondsSinceEpoch(data['expiresAt'] as int).toLocal():null);
  }
  Future<void> enable(RelayConfig c)=>_serialize(()async{
    if(!_current(c))throw const PushFailure('Remember this HTTPS connection before enabling push.');
    final status=await api.request(c,'GET');
    if(status['enabled']!=true)throw const PushFailure('Push is not enabled on this relay, or this viewer is not paired.');
    final m=await _messaging();
    final permission=await m.requestPermission(alert:true,badge:false,sound:true);
    if(permission.authorizationStatus!=AuthorizationStatus.authorized&&permission.authorizationStatus!=AuthorizationStatus.provisional)throw const PushFailure('Notification permission was not granted.');
    final String? token;
    try{token=await m.getToken();}
    catch(e){throw PushFailure(noPlayServices(e)?'This phone has no Google Play services, so push alerts cannot work here.':'Could not get a notification token from this phone. Try again later.');}
    if(token==null||token.isEmpty)throw const PushFailure('Notification registration is not ready. Try again.');
    if(!_current(c))throw const PushFailure('Connection changed.');
    final registered=await api.request(c,'PUT',token:token);
    if(registered['registered']!=true)throw const PushFailure('Registration was not accepted.');
    try{await storage.write(key:markerKey,value:connectionFingerprint(c));}
    catch(_){
      try{await api.request(c,'DELETE');}catch(_){}
      throw const PushFailure('Could not save notification preference. Check relay registration before retrying.');
    }
    _listen(m);
  });
  void _listen(FirebaseMessaging m){
    _tokenRefresh??=m.onTokenRefresh.listen((_)=>unawaited(resume().catchError((Object _){})));
    _messages??=FirebaseMessaging.onMessage.listen((_){
      if(_disposed)return;
      ref.invalidate(activityProvider);ref.invalidate(devicesProvider);
    });
  }
  Future<void> resume()=>_serialize(()async{
    if(!pushPlatformSupported)return;
    final c=ref.read(configProvider);
    if(c==null||!remote(c)||!_current(c)||!await optedIn(c))return;
    final status=await api.request(c,'GET');
    if(status['enabled']!=true)return;
    final m=await _messaging();
    final settings=await m.getNotificationSettings();
    if(settings.authorizationStatus!=AuthorizationStatus.authorized&&settings.authorizationStatus!=AuthorizationStatus.provisional){
      await api.request(c,'DELETE');await storage.delete(key:markerKey);return;
    }
    final token=await m.getToken();
    if(token!=null&&token.isNotEmpty&&_current(c)&&await optedIn(c)){
      await api.request(c,'PUT',token:token);_listen(m);
    }
    if(!_disposed)ref.invalidate(pushInfoProvider);
  });
  // Stop local renewal first. A failed remote deletion must be shown to user.
  Future<void> _disable(RelayConfig c)async{
    await storage.delete(key:markerKey);
    await _tokenRefresh?.cancel();_tokenRefresh=null;
    await api.request(c,'DELETE');
  }
  Future<void> disable(RelayConfig c)=>_serialize(()=>_disable(c));
  Future<void> detach(RelayConfig? c)=>_serialize(()async{
    if(!pushPlatformSupported||c==null||!remote(c))return;
    if(await optedIn(c))await _disable(c);
  });
  void dispose(){
    _disposed=true;unawaited(_tokenRefresh?.cancel());unawaited(_messages?.cancel());
  }
}
final pushServiceProvider=Provider<PushService>((ref){
  final service=PushService(ref);ref.onDispose(service.dispose);return service;
});
final pushInfoProvider=FutureProvider.autoDispose<PushInfo>((ref)async{
  final c=ref.watch(configProvider);
  ref.watch(rememberedProvider);
  if(c==null||!remote(c))return const PushInfo();
  return ref.watch(pushServiceProvider).info(c);
});

/// Firebase Messaging fails this way on Android without Google Play services
/// (emulator images, de-Googled phones).
bool noPlayServices(Object e){
  final t=e.toString();
  return t.contains('SERVICE_NOT_AVAILABLE')||t.contains('MISSING_INSTANCEID_SERVICE')||t.contains('AUTHENTICATION_FAILED')||t.toLowerCase().contains('google play');
}
