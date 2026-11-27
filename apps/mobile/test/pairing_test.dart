import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/connection.dart';
void main(){
  test('pairing never sends secret in URL and only accepts viewer credentials',()async{
    final code=List.filled(64,'a').join(),token=List.filled(64,'b').join();
    final client=MockClient((request)async{
      expect(request.url.toString(),'https://sync.example.com/v1/pairing/claim');
      expect(request.followRedirects,isFalse);
      expect(jsonDecode(request.body),{'code':code});
      return http.Response(jsonEncode({'token':token,'scope':'viewer','viewerId':'fixture'}),200);
    });
    final result=await claimViewer('https://sync.example.com',code,client:client);
    expect(result.token,token);
    await expectLater(claimViewer('http://sync.example.com',code,client:client),throwsA(isA<PairingException>()));
  });
  test('expired code never becomes a connection',()async{
    final client=MockClient((_)async=>http.Response('{}',401));
    await expectLater(claimViewer('https://sync.example.com',List.filled(64,'a').join(),client:client),throwsA(isA<PairingException>()));
  });
}
