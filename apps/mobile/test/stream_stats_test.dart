import 'package:flutter_test/flutter_test.dart';
import 'package:sanser_mobile/src/screens.dart';

void main() {
  test('session stats read as plain Vietnamese', () {
    expect(routeLabel('direct'), 'Trực tiếp');
    expect(routeLabel('relay'), 'Relay');
    expect(
      streamStatsLine({'videoFps': 59.6, 'displayFps': 60}),
      'Nhận 60 khung/giây · hiển thị 60 khung/giây',
    );
    expect(
      streamStatsLine({
        'videoFps': 30,
        'nackRequestsPerSecond': 4.2,
        'audioConcealedPerSecond': 0.4,
      }),
      'Nhận 30 khung/giây · xin gửi lại 4 lần/giây',
    );
  });
}
