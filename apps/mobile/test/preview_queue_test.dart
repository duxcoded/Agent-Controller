import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/tasks/preview_queue.dart';

void main(){
  test('preview queue edits are bounded, ordered and isolated',(){
    final queue=PreviewQueueController();
    addTearDown(queue.dispose);
    queue.add('  Test build  ','Codex','Mobile');
    expect(queue.state.tasks.last.title,'Test build');
    final id=queue.state.tasks.last.id;
    queue.move(id,-1);
    expect(queue.state.tasks[2].id,id);
    queue.togglePause();
    expect(queue.state.paused,isTrue);
    queue.remove(id);
    expect(queue.state.tasks.length,3);
    queue.add('','Codex','Mobile');
    queue.add('bad','Unknown','Mobile');
    expect(queue.state.tasks.length,3);
    queue.reset();
    expect(queue.state.paused,isFalse);
    expect(queue.state.tasks.map((t)=>t.id),[1,2,3]);
  });
}
