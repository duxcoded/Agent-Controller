import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/state.dart';
void main(){
  test('remote config requires HTTPS origin and separate 64 hex credential',(){
    final token=List.filled(64,'a').join();
    expect(validRemoteConfig('https://sync.example.com',token),isTrue);
    for(final u in ['http://sync.example.com','https://user@sync.example.com','https://sync.example.com/path','https://sync.example.com/?x=1','https://sync.example.com/#x']){
      expect(validRemoteConfig(u,token),isFalse);
    }
    expect(validRemoteConfig('https://sync.example.com','short'),isFalse);
  });
}
