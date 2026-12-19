import 'package:airlink/hotspot.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('hotspot failures name the exact cause in Arabic', () {
    expect(hotspotFailureArabic('denied', null), contains('صلاحية'));
    expect(hotspotFailureArabic('denied_permanent', null), contains('نهائياً'));
    expect(hotspotFailureArabic('failed', 4), contains('ممنوع'));
    expect(hotspotFailureArabic('failed', 1), contains('قناة'));
    expect(hotspotFailureArabic('timeout', null), contains('ما رد'));
    expect(hotspotFailureArabic('unverified', null), contains('مش شغالة'));
    expect(hotspotFailureArabic('wifi_off', null), contains('الواي فاي مطفي'));
    expect(hotspotFailureArabic('location_off', null), contains('الموقع مطفي'));
    expect(
      hotspotFailureArabic('exception', 'SecurityException'),
      contains('SecurityException'),
    );
  });

  test('hotspot permission state is explicit, never silent', () {
    expect(hotspotPermissionLabel(true, arabic: true), contains('ممنوحة'));
    expect(hotspotPermissionLabel(false, arabic: true), contains('غير ممنوحة'));
    expect(hotspotPermissionLabel(null, arabic: false), contains('checking'));
  });

  test('QR stays hidden until a hotspot is actually on', () {
    expect(
      hotspotQrVisible(appHotspotReady: false, manualConfirmed: false),
      isFalse,
    );
    expect(
      hotspotQrVisible(appHotspotReady: true, manualConfirmed: false),
      isTrue,
    );
    expect(
      hotspotQrVisible(appHotspotReady: false, manualConfirmed: true),
      isTrue,
    );
  });
}
