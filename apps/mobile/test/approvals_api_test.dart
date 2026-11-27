import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/state.dart';
import 'package:pygg_sync/features/approvals/approval_widgets.dart';

final config=RelayConfig('https://sync.example.com',List.filled(64,'a').join());
const deviceId='0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
const approvalId='3f2b8c1e-9d4a-4c6b-8e2f-1a2b3c4d5e6f';

Map<String,Object> raw({Object? id=approvalId,Object? key,Object? tool='Bash',Object? summary='rm -rf build/',int life=300000})=>{
  if(id!=null)'approvalId':id,'sessionKey':key??List.filled(64,'b').join(),if(tool!=null)'tool':tool,if(summary!=null)'summary':summary,
  'createdAt':1764000000000,'expiresAt':1764000000000+life,
};

void main(){
  test('decide posts exactly the contract body with the viewer bearer',()async{
    late http.Request seen;
    final client=MockClient((req)async{seen=req;return http.Response('{"ok":true}',200);});
    await const ApprovalApi().decide(config,deviceId:deviceId,approvalId:approvalId,allow:true,client:client);
    expect(seen.method,'POST');
    expect(seen.url.toString(),'https://sync.example.com/v1/approvals/decide');
    expect(seen.followRedirects,false);
    expect(seen.headers['Authorization'],'Bearer ${config.token}');
    expect(seen.headers['Content-Type'],startsWith('application/json'));
    expect(jsonDecode(seen.body),{'deviceId':deviceId,'approvalId':approvalId,'behavior':'allow'});
  });

  test('deny sends behavior deny',()async{
    final client=MockClient((req)async{
      expect((jsonDecode(req.body) as Map)['behavior'],'deny');
      return http.Response('{"ok":true}',200);
    });
    await const ApprovalApi().decide(config,deviceId:deviceId,approvalId:approvalId,allow:false,client:client);
  });

  test('unknown/expired and already decided are reported as gone',()async{
    for(final (status,error) in [(404,'approval_unavailable'),(409,'already_decided')]){
      final client=MockClient((_)async=>http.Response(jsonEncode({'error':error}),status));
      await expectLater(const ApprovalApi().decide(config,deviceId:deviceId,approvalId:approvalId,allow:true,client:client),
        throwsA(isA<ApprovalFailure>().having((e)=>e.gone,'gone',true)));
    }
    final server=MockClient((_)async=>http.Response('oops',500));
    await expectLater(const ApprovalApi().decide(config,deviceId:deviceId,approvalId:approvalId,allow:true,client:server),
      throwsA(isA<ApprovalFailure>().having((e)=>e.gone,'gone',false)));
  });

  test('setAway puts the contract body and returns the relay state',()async{
    final client=MockClient((req)async{
      expect(req.method,'PUT');
      expect(req.url.path,'/v1/devices/away');
      expect(jsonDecode(req.body),{'deviceId':deviceId,'on':true});
      return http.Response('{"away":{"on":true,"changedAt":1764000000000}}',200);
    });
    final away=await const ApprovalApi().setAway(config,deviceId:deviceId,on:true,client:client);
    expect(away.on,isTrue);
    expect(away.changedAt,isNotNull);
  });

  test('approvals that break the contract are dropped, valid ones kept',(){
    expect(Approval.tryParse(raw()),isNotNull);
    expect(Approval.tryParse(raw(summary:'')),isNotNull);
    for(final bad in [raw(id:'not-a-uuid'),raw(key:'short'),raw(tool:'rm -rf'),raw(summary:'x'*301),raw(life:0),raw(tool:null),'nope']){
      expect(Approval.tryParse(bad),isNull,reason:'$bad');
    }
    final d=Device.fromJson({'deviceId':deviceId,'name':'pc','online':true,'platform':'win32','providers':const [],
      'approvals':[raw(),raw(id:'bad')],'away':{'on':true,'changedAt':null}});
    expect(d.approvals.length,1);
    expect(d.away?.on,isTrue);
    final old=Device.fromJson({'deviceId':deviceId,'name':'pc','online':true,'platform':'win32','providers':const []});
    expect(old.approvals,isEmpty);
    expect(old.away,isNull);
  });

  test('countdown text',(){
    expect(countdownText(const Duration(minutes:4,seconds:7)),'4:07');
    expect(countdownText(const Duration(seconds:-3)),'0:00');
  });

  testWidgets('Away switch calls the relay and explains both states',(tester)async{
    final calls=<bool>[];
    final api=_AwayApi(calls);
    final device=Device(id:deviceId,name:'my-pc',online:true,platform:'win32',providers:const {},away:const AwayState(on:false));
    await tester.pumpWidget(ProviderScope(overrides:[
      configProvider.overrideWith((ref)=>config),
      devicesProvider.overrideWith((ref)async=>[device]),
      approvalApiProvider.overrideWithValue(api),
    ],child:MaterialApp(home:Scaffold(body:AwayTile(device:device)))));
    expect(find.text('my-pc asks on screen as usual.'),findsOneWidget);
    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(calls,[true]);
    expect(find.text('Claude Code permission prompts on my-pc wait up to 5 min for you here.'),findsOneWidget);
    await tester.pump(const Duration(milliseconds:300));
  });

  testWidgets('older relays without Away show why the switch is missing',(tester)async{
    final device=Device(id:deviceId,name:'my-pc',online:true,platform:'win32',providers:const {});
    await tester.pumpWidget(ProviderScope(child:MaterialApp(home:Scaffold(body:AwayTile(device:device)))));
    expect(find.byType(Switch),findsNothing);
    expect(find.textContaining('needs an updated relay'),findsOneWidget);
  });
}

class _AwayApi extends ApprovalApi {
  _AwayApi(this.calls);
  final List<bool> calls;
  @override
  Future<AwayState> setAway(RelayConfig config,{required String deviceId,required bool on,http.Client? client})async{
    calls.add(on);
    await Future<void>.delayed(const Duration(milliseconds:100));
    return AwayState(on:on,changedAt:DateTime.now());
  }
}
