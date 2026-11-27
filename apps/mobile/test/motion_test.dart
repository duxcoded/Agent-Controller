import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/shared/components.dart';

Widget _host(Widget child,{bool still=false})=>MaterialApp(home:MediaQuery(
  data:MediaQueryData(disableAnimations:still),child:Scaffold(body:Center(child:child))));

void main(){
  testWidgets('live dot is static when the system removes animations',(tester)async{
    await tester.pumpWidget(_host(const LiveDot(color:Colors.green),still:true));
    // A repeating pulse would never settle; with animations removed it must.
    await tester.pumpAndSettle();
    expect(tester.hasRunningAnimations,isFalse);
  });

  testWidgets('live dot pulses otherwise',(tester)async{
    await tester.pumpWidget(_host(const LiveDot(color:Colors.green)));
    await tester.pump(const Duration(milliseconds:100));
    expect(tester.hasRunningAnimations,isTrue);
  });

  testWidgets('rolling number lands on the new value',(tester)async{
    Widget number(String v,{bool still=false})=>_host(RollingNumber(v),still:still);
    await tester.pumpWidget(number('1'));
    await tester.pumpWidget(number('2'));
    await tester.pumpAndSettle();
    expect(find.text('2'),findsOneWidget);
    expect(find.text('1'),findsNothing);
    // With animations removed, changes are instant: no settling needed.
    await tester.pumpWidget(number('3',still:true));
    await tester.pumpAndSettle();
    await tester.pumpWidget(number('4',still:true));
    await tester.pump();
    await tester.pump();
    expect(find.text('4'),findsOneWidget);
    expect(find.text('3'),findsNothing);
  });
}
