import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/hosts/error_panel.dart';

void main() {
  testWidgets('message, and Try again only when retrying can help', (t) async {
    var tries = 0;
    await t.pumpWidget(MaterialApp(home: Scaffold(body: Column(children: [SshErrorPanel('Could not read.', onRetry: () => tries++), const SshErrorPanel('Blocked.')]))));
    expect(find.text('Could not read.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    await t.tap(find.text('Try again'));
    expect(tries, 1);
  });
}
