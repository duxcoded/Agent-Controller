import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/push.dart';

void main(){
  final config=RelayConfig('https://sync.example.com',List.filled(64,'a').join());
  test('push registration sends the registration token only in authenticated body',()async{
    final client=MockClient((req)async{
      expect(req.url.toString(),'https://sync.example.com/v1/push');
      expect(req.followRedirects,false);
      expect(req.headers['Authorization'],'Bearer ${config.token}');
      expect(jsonDecode(req.body),{'token':'registration'});
      return http.Response('{"enabled":true,"registered":true}',200);
    });
    expect((await const PushApi().request(config,'PUT',token:'registration',client:client))['registered'],true);
  });
  test('unsupported viewer returns disabled without exposing a secret',()async{
    final client=MockClient((_)async=>http.Response('{}',403));
    expect((await const PushApi().request(config,'GET',client:client))['enabled'],false);
    expect(connectionFingerprint(config),isNot(contains(config.token)));
  });
}
