import 'package:flutter_test/flutter_test.dart';
import 'package:sanser_mobile/src/preferences.dart';

void main() {
  test('higher bitrate ceilings are kept and unknown ones fall back', () {
    for (final rate in [16, 20, 25, 30]) {
      final saved = const MobilePreferences().copyWith(videoBitrateMbps: rate);
      expect(MobilePreferences.fromJson(saved.toJson()).videoBitrateMbps, rate);
    }
    expect(
      MobilePreferences.fromJson({'videoBitrateMbps': 60}).videoBitrateMbps,
      6,
    );
    // The engine accepts at most 50 Mbps.
    expect(
      videoBitrateChoices.every((rate) => rate >= 1 && rate <= 50),
      isTrue,
    );
  });
}
