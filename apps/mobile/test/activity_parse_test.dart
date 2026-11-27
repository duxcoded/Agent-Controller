import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/activity.dart';
import 'package:pygg_sync/features/notifications/notifications.dart';

const dev='0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e';
Map<String,Object?> base(int id,Map<String,Object?> extra)=>{'id':id,'deviceId':dev,'receivedAt':1764000000000,...extra};

void main(){
  test('entries the relay adds over time parse even without a PC name',(){
    // Shapes as written by apps/server/src/remote/store.mjs.
    final raw=[
      base(1,{'deviceName':'my-pc','kind':'device_offline','lastSeen':1763999990000,'active':2}),
      base(2,{'kind':'approval_decided','behavior':'allow','tool':'Bash','sessionKey':'a'*64}),
      base(3,{'kind':'away_changed','on':true,'by':'viewer'}),
      base(4,{'kind':'command_sent','type':'start'}),
      base(5,{'kind':'command_finished','type':'start','ok':false,'error':'busy'}),
      base(6,{'kind':'something_new'}),
      base(7,{'kind':'command_sent','type':'decide'}),
      base(8,{'kind':'command_finished','type':'continue','ok':true}),
    ];
    final parsed=[for(final r in raw) ActivityEntry.tryParse(r)];
    expect(parsed.every((e)=>e!=null),isTrue);
    final e=parsed.cast<ActivityEntry>();
    expect(e[0].title,'PC went offline');
    expect(needsAttention(e[0]),isTrue);
    expect(e[1].deviceName,'');
    expect(e[1].withDeviceName('my-pc').deviceName,'my-pc');
    expect(activityHeadline(e[1]),'Allowed Bash from phone');
    expect(activityHeadline(e[2]),'Away turned on');
    expect(activityHeadline(e[3]),'Task sent from phone');
    expect(activityHeadline(e[4]),'Task failed: busy');
    expect(e[5].title,'Activity reported');
    expect(e[6].title,'Approval answer sent from phone');
    expect(e[7].title,'Continued on PC');
  });

  test('a malformed entry is dropped on its own',(){
    expect(ActivityEntry.tryParse({'id':'7','deviceId':dev,'kind':'x','receivedAt':1}),isNull);
    expect(ActivityEntry.tryParse({'id':7,'kind':'x','receivedAt':1}),isNull);
    expect(ActivityEntry.tryParse('nope'),isNull);
    expect(ActivityEntry.tryParse(base(8,{'kind':'session_observed','status':42})),isNotNull);
  });
}
