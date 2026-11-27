import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/session.dart';
import 'package:pygg_sync/main.dart';
import 'package:pygg_sync/shared/nav_bar.dart';

void main() {
  testWidgets('signed out on a phone: Scan the QR sits above the floating bar', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ProviderScope(
        overrides: [signedOutNoticeProvider.overrideWith((_) => signedOutFrom('my-pc'))],
        child: const PyggSyncApp()));
    await tester.pumpAndSettle();
    expect(find.text('Signed out'), findsOneWidget);
    final button = tester.getRect(find.widgetWithText(FilledButton, 'Scan the QR'));
    final bar = tester.getRect(find.byType(SyncNavBar));
    expect(button.bottom, lessThan(bar.top), reason: 'the button must not be under the bar');
  });
}
