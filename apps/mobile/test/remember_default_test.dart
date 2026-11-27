import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/settings/settings.dart';

void main() {
  testWidgets('a new connection is remembered unless the user turns it off', (tester) async {
    tester.view.physicalSize = const Size(1080, 4000);
    tester.view.devicePixelRatio = 2.75;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ProviderScope(child: MaterialApp(home: SettingsPage())));
    await tester.pumpAndSettle();
    final remember = find.widgetWithText(SwitchListTile, 'Remember on this phone');
    expect(tester.widget<SwitchListTile>(remember).value, isTrue);
    expect(find.textContaining('Stays connected after the app restarts or updates'), findsOneWidget);
    await tester.tap(remember);
    await tester.pumpAndSettle();
    expect(find.textContaining('Not saved: after the app restarts or updates'), findsOneWidget);
  });
}
