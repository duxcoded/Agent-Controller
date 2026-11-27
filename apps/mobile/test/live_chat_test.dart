import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/features/sessions/session_chat.dart';

TranscriptMessage m(String role, String text) => TranscriptMessage(role: role, text: text);

void main() {
  final asked = [m('user', 'Create notes-1.txt'), m('tool', 'Used Write')];

  test('a tool waiting for approval reads as a request, not as done', () {
    expect(liveChat(asked, pendingTool: 'Write').last.text, 'Wants to use Write · waiting for you');
    expect(liveChat(asked, pendingTool: '').last.text, 'Wants to use Write · waiting for you', reason: 'tool taken from the line');
    expect(liveChat(asked).last.text, 'Used Write');
  });

  test('a settled reply shows before the conversation file has it, once', () {
    final shown = liveChat(asked, settledReply: 'I created notes-1.txt.');
    expect(shown.last.role, 'assistant');
    expect(shown.last.text, 'I created notes-1.txt.');
    final caughtUp = [...asked, m('assistant', 'I created notes-1.txt.')];
    expect(liveChat(caughtUp, settledReply: 'I created notes-1.txt.'), hasLength(3), reason: 'no duplicate once the file has it');
    expect(liveChat(asked, pendingTool: 'Write', settledReply: 'old reply').last.text, startsWith('Wants to use'), reason: 'no reply while it still waits');
  });
}
