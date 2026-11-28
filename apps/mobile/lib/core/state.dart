import 'relay_clock.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'models.dart';
import 'connection.dart';
import 'e2ee/heartbeat_opener.dart';
/// Keeps the per-PC high-water mark and the last opened heartbeat.
final heartbeatOpenerProvider=Provider<HeartbeatOpener>((_)=>HeartbeatOpener());
final vaultProvider=Provider<ConnectionVault>((_)=>const ConnectionVault());
final rememberedProvider=StateProvider<bool>((_)=>false);
final storageWarningProvider=StateProvider<String?>((_)=>null);

/// The relay no longer accepts this phone's login (401): the PC that added
/// it removed it, or the relay revoked it. Carries the connection it was
/// sent with, so a reply for an older connection never signs out a new one.
class RelayUnauthorized implements Exception {
  const RelayUnauthorized(this.config);
  final RelayConfig config;
  @override
  String toString()=>'Relay returned 401';
}

// Dark is the designed default; light and system remain selectable in Settings.
final themeModeProvider = StateProvider<ThemeMode>((ref) => ThemeMode.dark);
final previewProvider = StateProvider<bool>((ref) => false);
final previewReadProvider = StateProvider<Set<String>>((ref) => {});
final configProvider = StateProvider<RelayConfig?>((ref) => null);
final devicesProvider = FutureProvider<List<Device>>((ref) async {
  final config = ref.watch(configProvider);
  if (config == null) return [];
  if(!validRelayConfig(config.url,config.token))throw StateError('Invalid relay configuration');
  final uri = Uri.parse(config.url);
  final client = http.Client();
  ref.onDispose(client.close);
  final req = http.Request('GET',uri.replace(path:'/v1/devices'))
    ..followRedirects = false
    ..headers['Authorization'] = 'Bearer ${config.token}';
  final decoded = await (() async {
    final response=await client.send(req);
    RelayClock.observe(response.headers);
    if(response.statusCode==401)throw RelayUnauthorized(config);
    if(response.statusCode!=200)throw StateError('Relay returned ${response.statusCode}');
    const maxBytes=4*1024*1024;
    if((response.contentLength??0)>maxBytes)throw StateError('Relay response too large');
    final buffer=BytesBuilder(copy:false);
    await for(final chunk in response.stream){
      if(buffer.length+chunk.length>maxBytes)throw StateError('Relay response too large');
      buffer.add(chunk);
    }
    return jsonDecode(utf8.decode(buffer.takeBytes())) as Map<String,dynamic>;
  })().timeout(const Duration(seconds: 8),onTimeout:(){client.close();throw StateError('Relay timeout');});
  final expected=uri.scheme=='https'?'self-hosted':'development';
  if(decoded['mode']!=expected||decoded['devices'] is! List||(decoded['devices'] as List).length>100)throw StateError('Unexpected relay response');
  // PCs that require signed commands send a sealed, signed heartbeat
  // (docs/51 step 4): show only what could be verified and opened.
  final opener=ref.read(heartbeatOpenerProvider);
  return [for(final d in decoded['devices'] as List) Device.fromJson(await opener.open(d as Map<String,dynamic>))];
});
bool validLocalConfig(String url, String token) {
  final uri=Uri.tryParse(url.trim());
  return uri != null && uri.scheme=='http' && ['10.0.2.2','127.0.0.1','localhost'].contains(uri.host)
    && uri.userInfo.isEmpty && !uri.hasQuery && !uri.hasFragment
    && (uri.path.isEmpty || uri.path=='/') && token.length>=32;
}

bool validRemoteConfig(String url,String token)=>validHttpsOrigin(url)&&validSecret(token);
bool validRelayConfig(String url,String token)=>validRemoteConfig(url,token)||(kDebugMode&&validLocalConfig(url,token));
