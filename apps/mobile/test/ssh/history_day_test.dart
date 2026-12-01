import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/features/ssh/hosts/logs_page.dart';

void main() {
  const loc = DefaultMaterialLocalizations();
  test('calendar days, not "24 h ago", around midnight', () {
    final now = DateTime(2026, 11, 30, 0, 5);
    expect(historyDay(DateTime(2026, 11, 30, 0, 1), now, loc), 'Today');
    expect(historyDay(DateTime(2026, 11, 29, 23, 59), now, loc), 'Yesterday', reason: '6 minutes ago, but yesterday');
    expect(historyDay(DateTime(2026, 11, 28, 23, 59), now, loc), loc.formatMediumDate(DateTime(2026, 11, 28)));
  });

  test('another year shows the year', () {
    final now = DateTime(2027, 1, 1, 9);
    expect(historyDay(DateTime(2026, 12, 31, 22), now, loc), 'Yesterday');
    expect(historyDay(DateTime(2026, 12, 20), now, loc), contains('2026'));
  });

  test('DST-length days still count as one', () {
    // Local DST shifts make some days 23 or 25 h; inDays on midnights must not skip.
    final now = DateTime(2026, 3, 30, 1);
    expect(historyDay(DateTime(2026, 3, 29, 2), now, loc), 'Yesterday');
  });
}
