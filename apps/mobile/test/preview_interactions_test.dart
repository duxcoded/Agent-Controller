import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/sessions/preview_interactions.dart';

void main(){
  test('sample decisions and drafts are scoped and resettable',(){
    final store=PreviewInteractions();addTearDown(store.dispose);
    expect(store.addDraft('unknown','not allowed'),isFalse);
    expect(store.addDraft('sample-1','  local message  '),isTrue);
    expect(store.state['sample-1']!.drafts,['local message']);
    store.decide('sample-1','Approved in preview');
    expect(store.state['sample-1']!.decision,isNull);
    store.decide('sample-2','Denied in preview');
    store.decide('sample-2','Approved in preview');
    expect(store.state['sample-2']!.decision,'Denied in preview');
    for(var i=0;i<19;i++){expect(store.addDraft('sample-1','draft $i'),isTrue);}
    expect(store.addDraft('sample-1','too many'),isFalse);
    store.reset();
    expect(store.state,isEmpty);
  });
}
