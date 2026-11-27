import 'dart:convert';
import 'connection.dart';

class PairingQr {
  const PairingQr({required this.origin,required this.code});
  final String origin,code;
  static PairingQr? parse(String? raw){
    if(raw==null||raw.length>1024)return null;
    try{
      final v=jsonDecode(raw);
      if(v is! Map<String,dynamic>||v.length!=4||v['version']!=1||v['kind']!='pygg-sync-viewer'||v['origin'] is! String||v['code'] is! String)return null;
      final origin=v['origin'] as String,code=v['code'] as String;
      if(origin.length>512||origin.contains(RegExp(r'[\x00-\x20\x7f\\]'))||!validHttpsOrigin(origin)||!validSecret(code))return null;
      return PairingQr(origin:origin,code:code);
    }catch(_){return null;}
  }
}
