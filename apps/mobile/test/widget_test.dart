import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/shared/nav_bar.dart';
import 'package:pygg_sync/main.dart';
import 'package:pygg_sync/core/state.dart';

void main() {
  test('local development URL validation', () {
    final secret = List.filled(32, 'a').join();
    expect(validLocalConfig('http://10.0.2.2:8787', secret), isTrue);
    expect(validLocalConfig('https://example.com', secret), isFalse);
    expect(validLocalConfig('http://127.0.0.1:8787/path', secret), isFalse);
  });

  testWidgets('default app has no fabricated sessions and supports navigation', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const ProviderScope(child: PyggSyncApp()));
    await tester.pumpAndSettle();
    expect(find.text('Not paired yet'), findsOneWidget);

    Finder tab(String label) => find.descendant(of: find.byType(SyncNavBar), matching: find.bySemanticsLabel(label));
    await tester.tap(tab('Sessions'));
    await tester.pumpAndSettle();
    expect(find.text('No session data available'), findsOneWidget);

    await tester.tap(tab('Home'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Connection'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Design preview'), 200, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(SwitchListTile,'Design preview'));
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.tap(tab('Sessions'));
    await tester.pumpAndSettle();
    expect(find.text('Design preview · sample data only. No remote actions.'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('Implement authentication'), 200, scrollable: find.byType(Scrollable).first);
    expect(find.text('Implement authentication'), findsOneWidget);
  });
}
