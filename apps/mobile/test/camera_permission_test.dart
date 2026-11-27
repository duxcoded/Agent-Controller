import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:pygg_sync/shared/camera_permission.dart';

class FakeCheck extends PermissionCheck {
  FakeCheck(this.current, this.afterRequest);
  PermissionStatus current;
  final PermissionStatus afterRequest;
  int requests = 0, settings = 0;
  @override
  Future<PermissionStatus> status() async => current;
  @override
  Future<PermissionStatus> request() async {
    requests++;
    return current = afterRequest;
  }
  @override
  Future<bool> openSettings() async {
    settings++;
    return true;
  }
}

Future<bool?> run(WidgetTester tester, FakeCheck check, {String? tap}) async {
  bool? result;
  await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) => Scaffold(body: Center(child: TextButton(
    onPressed: () async => result = await ensureCameraPermission(context, purpose: 'To pair.', check: check),
    child: const Text('scan')))))));
  await tester.tap(find.text('scan'));
  await tester.pumpAndSettle();
  if (tap != null) {
    await tester.tap(find.text(tap));
    await tester.pumpAndSettle();
  }
  return result;
}

void main() {
  testWidgets('already granted: no dialog, straight to the camera', (tester) async {
    final c = FakeCheck(PermissionStatus.granted, PermissionStatus.granted);
    expect(await run(tester, c), isTrue);
    expect(c.requests, 0);
  });

  testWidgets('not asked yet: explains first, then shows the system prompt', (tester) async {
    final c = FakeCheck(PermissionStatus.denied, PermissionStatus.granted);
    await tester.pumpWidget(const SizedBox());
    final result = await run(tester, c, tap: 'Continue');
    expect(result, isTrue);
    expect(c.requests, 1);
  });

  testWidgets('the rationale says why and can be declined', (tester) async {
    final c = FakeCheck(PermissionStatus.denied, PermissionStatus.granted);
    bool? result;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) => Scaffold(body: TextButton(
      onPressed: () async => result = await ensureCameraPermission(context, purpose: 'To pair.', check: c), child: const Text('scan'))))));
    await tester.tap(find.text('scan'));
    await tester.pumpAndSettle();
    expect(find.text('Allow the camera to scan the QR'), findsOneWidget);
    expect(find.textContaining('only reads the QR code'), findsOneWidget);
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(c.requests, 0);
  });

  testWidgets('turned off for good: offers the phone settings', (tester) async {
    final c = FakeCheck(PermissionStatus.permanentlyDenied, PermissionStatus.permanentlyDenied);
    expect(await run(tester, c, tap: 'Open settings'), isFalse);
    expect(c.settings, 1);
    expect(c.requests, 0);
  });

  testWidgets('denied at the system prompt for good: offers settings too', (tester) async {
    final c = FakeCheck(PermissionStatus.denied, PermissionStatus.permanentlyDenied);
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) => Scaffold(body: TextButton(
      onPressed: () => ensureCameraPermission(context, purpose: 'To pair.', check: c), child: const Text('scan'))))));
    await tester.tap(find.text('scan'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Camera access is off'), findsOneWidget);
  });
}
