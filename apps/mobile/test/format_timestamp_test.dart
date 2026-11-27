import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/shared/components.dart';

void main(){
  final now=DateTime(2026,11,25,11,15,0);
  test('timestamps drop milliseconds and show a coarse age',(){
    expect(formatTimestamp(DateTime(2026,11,25,11,13,39,97),now:now),'2026-11-25 11:13:39 · 1 min ago');
    expect(formatTimestamp(DateTime(2026,11,25,11,14,50),now:now),'2026-11-25 11:14:50 · just now');
    expect(formatTimestamp(DateTime(2026,11,24,8,0,0),now:now),'2026-11-24 08:00:00 · 27 h ago');
    expect(formatTimestamp(DateTime(2026,11,20,8,0,0),now:now),'2026-11-20 08:00:00 · 5 days ago');
  });
  test('future timestamps from clock skew carry no age',(){
    expect(formatTimestamp(DateTime(2026,11,25,11,16,0),now:now),'2026-11-25 11:16:00');
  });
}
