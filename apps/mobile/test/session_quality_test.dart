import 'package:flutter_test/flutter_test.dart';
import 'package:sanser_mobile/src/session_quality.dart';

void main() {
  test('reports the median round trip and frame rate once', () {
    final quality = SessionQualityTracker();
    final rtt = [12, 13, 400, 12.5, 12];
    for (var i = 0; i < rtt.length; i++) {
      quality.add(atMs: i * 6000, rttMs: rtt[i], fps: i == 2 ? 3 : 60);
    }
    expect(quality.take(), {'seconds': 24, 'rttMs': 12.5, 'fps': 60.0});
    expect(quality.take(), isNull);
  });

  test('skips short sessions and values that cannot be right', () {
    final quality = SessionQualityTracker()
      ..add(atMs: 0, rttMs: 10, fps: 60)
      ..add(atMs: 19000, rttMs: 11, fps: 60);
    expect(quality.take(), isNull);
    quality
      ..add(atMs: 0, rttMs: double.nan, fps: 0)
      ..add(atMs: 30000, rttMs: 9000, fps: 500);
    expect(quality.take(), isNull);
    quality
      ..add(atMs: 0, rttMs: 20)
      ..add(atMs: 25000);
    expect(quality.take(), {'seconds': 25, 'rttMs': 20.0});
  });
}
