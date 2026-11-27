import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/onboarding/onboarding.dart';

void main(){
  testWidgets('onboarding is one page with the steps, what is shared and one action',(tester)async{
    tester.view.physicalSize=const Size(1080,6000);
    tester.view.devicePixelRatio=2.75;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const ProviderScope(child:MaterialApp(home:OnboardingPage())));
    await tester.pump(const Duration(seconds:1));
    expect(find.text('Run Pygg Sync on your PC'),findsOneWidget);
    expect(find.text('Show the QR on your PC'),findsOneWidget);
    expect(find.text('Scan it with this phone'),findsOneWidget);
    expect(find.text('Pair this phone'),findsWidgets);
    expect(find.text('Never: Prompts, conversation or source code'),findsOneWidget);
    expect(find.textContaining('planned'),findsNothing);
    expect(find.text('Continue'),findsNothing);
  });
}
