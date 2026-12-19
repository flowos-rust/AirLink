import 'package:airlink_core/airlink_core.dart';
import 'package:test/test.dart';

void main() {
  test('speed meter aggregates all files over a rolling window', () {
    final meter = SpeedMeter();
    final t0 = DateTime(2026, 12, 19, 13, 57);
    expect(meter.add(0, t0), 0);
    // Three files landing ~450 KB/s each: aggregate ~1.35 MB/s,
    // not one file's cumulative average.
    final speed = meter.add(1350000, t0.add(const Duration(seconds: 1)));
    expect(speed, closeTo(1350000, 1));
    // Old samples fall out of the window; a stall reads as slow,
    // not as a long-run average including setup time.
    meter.add(1350000, t0.add(const Duration(seconds: 2)));
    final stalled = meter.add(1400000, t0.add(const Duration(seconds: 5)));
    expect(stalled, lessThan(100000));
  });
}
