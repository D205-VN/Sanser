import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sanser_mobile/src/mobile_input.dart';
import 'package:sanser_mobile/src/native_engine.dart';

class SlowEngine extends NativeEngine {
  final sent = <(int, int, int, bool)>[];
  Completer<void> gate = Completer<void>();
  @override
  Future<void> remoteInput(
    String id,
    int kind, {
    int x = 0,
    int y = 0,
    int code = 0,
    int delta = 0,
    bool down = false,
  }) async {
    sent.add((kind, x, code, down));
    await gate.future;
  }
}

Future<void> frame() => Future<void>.delayed(Duration.zero);

void main() {
  test('a slow platform hop sends only the newest cursor position', () async {
    final engine = SlowEngine(),
        input = MobileInput(engine, 's', enabled: true);
    input.move(const Offset(.1, .5));
    await frame(); // first move goes out and waits on the platform
    for (var i = 2; i <= 9; i++) {
      input.move(Offset(i / 10, .5));
      await frame();
    }
    engine.gate.complete();
    await input.drain();
    expect(engine.sent.map((e) => e.$2), [
      (0.1 * 65535).round(),
      (0.9 * 65535).round(),
    ]);
    input.dispose();
  });

  test(
    'a click stays after the moves before it and at their position',
    () async {
      final engine = SlowEngine(),
          input = MobileInput(engine, 's', enabled: true);
      input.move(const Offset(.1, .5));
      await frame();
      input.move(const Offset(.3, .5));
      await frame();
      final click = input.button(0, true);
      input.move(const Offset(.8, .5));
      await frame();
      engine.gate.complete();
      await click;
      await input.drain();
      expect(engine.sent.map((e) => (e.$1, e.$2)), [
        (0, (0.1 * 65535).round()),
        (0, (0.3 * 65535).round()),
        (1, (0.3 * 65535).round()),
        (0, (0.8 * 65535).round()),
      ]);
      input.dispose();
    },
  );
}
