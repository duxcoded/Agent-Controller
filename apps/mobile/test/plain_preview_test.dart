import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/features/sessions/observed_session_card.dart';

void main() {
  test('the session preview line drops Markdown markup', () {
    expect(plainPreview('QA vòng 1 đang chạy tiếp:\n- ✅ **A3/A4:** máy ảo đã ghép'), 'QA vòng 1 đang chạy tiếp: ✅ A3/A4: máy ảo đã ghép');
    expect(plainPreview('## Done\nSee [the PR](https://x/1) and `main.dart`'), 'Done See the PR and main.dart');
    expect(plainPreview('> quoted\n* item'), 'quoted item');
    expect(plainPreview('2 * 3 = 6'), '2 * 3 = 6', reason: 'a lone asterisk is not markup');
  });

  test('MCP tool names read as tools', () {
    expect(toolName('mcp:ccd_turn'), 'ccd_turn (MCP)');
    expect(toolName('mcp__github__create_issue'), 'create_issue (github)');
    expect(toolName('Bash'), 'Bash');
  });
}
