import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'app.dart';
import 'core/state.dart';
import 'core/connection.dart';
import 'core/models.dart';
import 'core/push.dart' show pushPlatformSupported;
import 'core/session.dart';

export 'app.dart' show PyggSyncApp;

/// A push while the app is in the background or closed. Only `signed_out`
/// does anything: once the relay confirms it refused this phone's login, the
/// saved connection and the PCs paired through it are forgotten, and the
/// next start says why.
@pragma('vm:entry-point')
Future<void> backgroundPush(RemoteMessage message) async {
  if (message.data['kind'] != 'signed_out') return;
  try {
    final config = await const ConnectionVault().restore();
    if (config != null && await confirmSignedOut(config)) await clearSignedOut(config, notice: signedOutGeneric);
  } catch (_) {}
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (pushPlatformSupported) {
    // Builds without a Firebase config skip this; push then reports "not configured".
    try {
      if (Firebase.apps.isEmpty) await Firebase.initializeApp();
      FirebaseMessaging.onBackgroundMessage(backgroundPush);
    } catch (_) {}
  }
  const vault=ConnectionVault();
  RelayConfig? saved;String? warning;
  // The first start after an update can be slow (app optimisation, keystore);
  // give storage time and one retry before reporting a problem. Nothing here
  // ever deletes the saved connection.
  for(var attempt=0;attempt<2;attempt++){
    try{saved=await vault.restore().timeout(const Duration(seconds:10));warning=null;break;}
    catch(_){warning='Saved connection could not be restored. Check secure storage or reconnect.';
      await Future<void>.delayed(const Duration(milliseconds:500));}
  }
  String? notice;
  try{notice=await const FlutterSecureStorage().read(key:signedOutNoticeKey).timeout(const Duration(seconds:3));}catch(_){}
  runApp(ProviderScope(overrides:[
    signedOutNoticeProvider.overrideWith((_)=>saved==null?notice:null),
    configProvider.overrideWith((_)=>saved),
    rememberedProvider.overrideWith((_)=>saved!=null),
    storageWarningProvider.overrideWith((_)=>warning),
  ],child:const PyggSyncApp()));
}
