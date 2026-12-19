import 'package:airlink/hotspot.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('hotspot failures name the exact cause in Arabic', () {
    expect(hotspotFailureArabic('denied', null), contains('صلاحية'));
    expect(hotspotFailureArabic('denied_permanent', null), contains('نهائياً'));
    expect(hotspotFailureArabic('failed', 4), contains('ممنوع'));
    expect(hotspotFailureArabic('failed', 1), contains('قناة'));
    expect(
      hotspotFailureArabic('exception', 'SecurityException'),
      contains('SecurityException'),
    );
  });
}
