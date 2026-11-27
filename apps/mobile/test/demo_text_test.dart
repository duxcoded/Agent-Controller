import 'package:flutter_test/flutter_test.dart';
import 'package:pygg_sync/core/demo_names.dart';

void main() {
  test('outside screenshot mode, text is unchanged', () {
    const p = r'C:\Users\someone\Documents\proj\math.test.js';
    expect(demoText(p), p);
  });
}
