import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'models.dart';

bool validHttpsOrigin(String value){
  final uri=Uri.tryParse(value.trim());
  return uri!=null&&uri.scheme=='https'&&uri.host.isNotEmpty&&uri.userInfo.isEmpty&&!uri.hasQuery&&!uri.hasFragment
    &&(uri.path.isEmpty||uri.path=='/');
}
bool validSecret(String value)=>RegExp(r'^[a-f0-9]{64}$').hasMatch(value);

class ConnectionVault {
  const ConnectionVault({this.storage=const FlutterSecureStorage()});
  final FlutterSecureStorage storage;
  static const key='pygg_sync_viewer_v1';
  Future<RelayConfig?> restore() async {
    final raw=await storage.read(key:key);
    if(raw==null)return null;
    final data=jsonDecode(raw);
    if(data is! Map<String,dynamic>||data['url'] is! String||data['token'] is! String)throw StateError('Invalid saved connection');
    final url=data['url'] as String,token=data['token'] as String;
    if(!validHttpsOrigin(url)||!validSecret(token))throw StateError('Invalid saved connection');
    return RelayConfig(url,token);
  }
  Future<void> save(RelayConfig value) async{
    if(!validHttpsOrigin(value.url)||!validSecret(value.token))throw StateError('Only HTTPS viewer connections can be saved');
    await storage.write(key:key,value:jsonEncode({'url':value.url,'token':value.token}));
  }
  Future<void> clear()=>storage.delete(key:key);
}

class PairingException implements Exception{
  const PairingException(this.message);
  final String message;
}
Future<RelayConfig> claimViewer(String origin,String code,{http.Client? client}) async{
  if(!validHttpsOrigin(origin)||!validSecret(code))throw const PairingException('Enter a trusted HTTPS origin and a valid pairing code.');
  final owned=client==null;
  final connection=client??http.Client();
  try{
    final req=http.Request('POST',Uri.parse(origin.trim()).replace(path:'/v1/pairing/claim'))
      ..followRedirects=false
      ..headers['Content-Type']='application/json'
      ..body=jsonEncode({'code':code});
    return await (()async{
      final response=await connection.send(req);
      if(response.statusCode==401)throw const PairingException('Code invalid, expired or already used. Ask for a new code.');
      if(response.statusCode==429)throw const PairingException('Too many attempts. Try again later.');
      if(response.statusCode!=200)throw const PairingException('Pairing failed. Check the relay and ask for a new code if needed.');
      final bytes=BytesBuilder(copy:false);
      await for(final chunk in response.stream){
        if(bytes.length+chunk.length>4096)throw const PairingException('Unexpected pairing response.');
        bytes.add(chunk);
      }
      final data=jsonDecode(utf8.decode(bytes.takeBytes()));
      if(data is! Map<String,dynamic>||data['scope']!='viewer'||data['token'] is! String||!validSecret(data['token'] as String)){
        throw const PairingException('Unexpected pairing response.');
      }
      return RelayConfig(origin.trim(),data['token'] as String);
    })().timeout(const Duration(seconds:8),onTimeout:(){
      if(owned)connection.close();
      throw const PairingException('Pairing timed out. The code may have been consumed; ask the administrator to check and issue a new one.');
    });
  }on PairingException{rethrow;}
  catch(_){throw const PairingException('Unable to pair securely. Check your connection and the relay certificate.');}
  finally{if(owned)connection.close();}
}
