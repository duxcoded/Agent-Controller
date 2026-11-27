import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:pygg_sync/features/settings/pairing_scanner.dart';

void main(){
  Future<void> show(WidgetTester tester,MobileScannerErrorCode code,{VoidCallback? retry})=>
    tester.pumpWidget(MaterialApp(home:Scaffold(body:ScannerErrorView(code:code,onRetry:retry))));

  testWidgets('denied camera explains the fallback and offers retry',(tester)async{
    var retried=0;
    await show(tester,MobileScannerErrorCode.permissionDenied,retry:()=>retried++);
    expect(find.text('Camera access is off'),findsOneWidget);
    expect(find.textContaining('enter the code manually'),findsOneWidget);
    await tester.tap(find.text('Try again'));
    expect(retried,1);
  });

  testWidgets('missing camera does not offer a pointless retry',(tester)async{
    await show(tester,MobileScannerErrorCode.unsupported,retry:(){});
    expect(find.text('No camera available'),findsOneWidget);
    expect(find.text('Try again'),findsNothing);
  });
}
