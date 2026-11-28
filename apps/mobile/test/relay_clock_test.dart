import 'dart:io' show HttpDate;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pygg_sync/core/approvals.dart';
import 'package:pygg_sync/core/models.dart';
import 'package:pygg_sync/core/relay_clock.dart';

void main() {
  tearDown(RelayClock.reset);

  test('a phone clock off by minutes dates commands by the relay; small or absurd gaps are ignored', () {
    final now = DateTime.utc(2026, 11, 28, 2, 0, 0);
    RelayClock.observe({'date': HttpDate.format(now.subtract(const Duration(minutes: 3)))}, now: now);
    expect(RelayClock.offsetMs, -180000);
    RelayClock.observe({'date': HttpDate.format(now.add(const Duration(seconds: 2)))}, now: now);
    expect(RelayClock.offsetMs, 0);
    RelayClock.observe({'date': HttpDate.format(now.add(const Duration(days: 3)))}, now: now);
    expect(RelayClock.offsetMs, 0);
    RelayClock.observe({'date': 'not a date'}, now: now);
    expect(RelayClock.offsetMs, 0);
  });

  test('with the phone 5 min ahead, a PC approval due in 3 min is still open and a fresh PC QR is not expired', () {
    final real = DateTime.now();
    RelayClock.observe({'date': HttpDate.format(real.subtract(const Duration(minutes: 5)))}, now: real);
    final approval = Approval.tryParse({
      'approvalId': '9c8b7a6d-5e4f-4a3b-9c2d-1e0f9a8b7c6d', 'sessionKey': 'a' * 64, 'tool': 'Bash', 'summary': 'ls',
      'createdAt': real.subtract(const Duration(minutes: 6)).millisecondsSinceEpoch,
      'expiresAt': real.subtract(const Duration(minutes: 2)).millisecondsSinceEpoch,
    })!;
    expect(approval.expired(), isFalse, reason: 'by the relay clock it has about 3 min left');
    RelayClock.reset();
    expect(approval.expired(), isTrue, reason: 'by the phone clock alone it looked expired');
  });

  test('remote_control_off from an offline PC says the PC is offline', () async {
    final client = MockClient((_) async => http.Response('{"error":"remote_control_off"}', 409));
    final config = RelayConfig('https://relay.example', 'a' * 64);
    Future<String> stop(bool offline) async {
      try {
        await RemoteApi(offline: (_) => offline).stop(config, deviceId: '0f1e2d3c-4b5a-4968-8778-695a4b3c2d1e', managedId: 'm1', client: client);
        return 'sent';
      } on ApprovalFailure catch (e) {
        return e.message;
      }
    }
    expect(await stop(true), contains('This PC is offline'));
    expect(await stop(false), contains('Remote control is off'));
  });
}
