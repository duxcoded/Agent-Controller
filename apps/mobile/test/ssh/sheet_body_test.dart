import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/terminal/sheet_body.dart';

void main() {
  testWidgets('keyboard up + large text: the field and the main button stay above the keyboard', (t) async {
    t.view.physicalSize = const Size(1080, 2280);
    t.view.devicePixelRatio = 2.625;
    addTearDown(t.view.reset);
    const keyboard = 330.0;
    await t.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(viewInsets: const EdgeInsets.only(bottom: keyboard), textScaler: const TextScaler.linear(1.3)),
          child: Scaffold(
            resizeToAvoidBottomInset: false,
            body: Align(
              alignment: Alignment.bottomCenter,
              child: SheetBody(
                footer: FilledButton(onPressed: () {}, child: const Text('Add and open')),
                children: [
                  for (var i = 0; i < 12; i++) Padding(padding: const EdgeInsets.all(8), child: Text('Line $i of a long sheet')),
                  const TextField(key: Key('field')),
                ],
              ),
            ),
          ),
        ),
      ),
    ));
    final screenH = t.view.physicalSize.height / t.view.devicePixelRatio;
    final visibleBottom = screenH - keyboard;
    expect(t.getRect(find.text('Add and open')).bottom, lessThanOrEqualTo(visibleBottom));
    await t.ensureVisible(find.byKey(const Key('field')));
    await t.pumpAndSettle();
    expect(t.getRect(find.byKey(const Key('field'))).bottom, lessThanOrEqualTo(visibleBottom));
  });
}
