import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/version.dart';

void main() {
  test('appVersion matches pubspec.yaml', () {
    final v = RegExp(r'^version:\s*([0-9.]+)', multiLine: true).firstMatch(File('pubspec.yaml').readAsStringSync())!.group(1);
    expect(appVersion, v);
  });
}
