import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/pairing_qr.dart';
void main(){
  test('QR parser accepts only known structured viewer payload',(){
    final code=List.filled(64,'a').join();
    final value={'version':1,'kind':'pygg-sync-viewer','origin':'https://sync.example.com','code':code};
    expect(PairingQr.parse(jsonEncode(value))?.origin,'https://sync.example.com');
    expect(PairingQr.parse(jsonEncode({...value,'kind':'device'})),isNull);
    expect(PairingQr.parse(jsonEncode({...value,'origin':'https://user@sync.example.com'})),isNull);
    expect(PairingQr.parse(jsonEncode({...value,'origin':'http://sync.example.com'})),isNull);
    expect(PairingQr.parse(jsonEncode({...value,'unexpected':true})),isNull);
    expect(PairingQr.parse('https://sync.example.com/?code=$code'),isNull);
  });
}
