import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sanser_mobile/src/mobile_input.dart';
import 'package:sanser_mobile/src/native_engine.dart';
import 'package:sanser_mobile/src/touch_surface.dart';

class ScrollEngine extends NativeEngine {
  final sent = <(int kind, int code, int delta)>[];
  Completer<void>? gate;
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
    sent.add((kind, code, delta));
    await gate?.future;
  }

  @override
  Future<void> viewport(String id, double scale, double x, double y) async {}
}

Future<void> frame() => Future<void>.delayed(Duration.zero);

Future<void> swipe(
  WidgetTester tester,
  Offset from,
  Offset step,
  int count,
) async {
  final finger = await tester.startGesture(from);
  var at = from;
  for (var i = 0; i < count; i++) {
    at += step;
    await finger.moveTo(at);
    await tester.pump(const Duration(milliseconds: 40));
  }
  await finger.up();
  await tester.pump();
}

Widget surface(MobileInput input) => MaterialApp(
  home: SizedBox.expand(
    child: MobileTouchSurface(
      input: input,
      mode: TouchMode.direct,
      videoSize: const Size(800, 600),
    ),
  ),
);

void main() {
  test('smooth scroll that piles up behind a slow hop goes out as one', () async {
    final engine = ScrollEngine()..gate = Completer<void>();
    final input = MobileInput(
      engine,
      's',
      enabled: true,
      preciseScroll: () => true,
    );
    input.smoothScroll(const Offset(0, 50));
    await frame();
    for (var i = 0; i < 5; i++) {
      input.smoothScroll(const Offset(0, 20.5));
      await frame();
    }
    engine.gate!.complete();
    await input.drain();
    // 102.5 units: the half unit waits for the next scroll instead of being lost.
    expect(engine.sent, [(3, 2, 50), (3, 2, 102)]);
    input.smoothScroll(const Offset(0, .5));
    await input.drain();
    expect(engine.sent.last, (3, 2, 1));
    input.dispose();
  });

  test('older hosts never get smooth scroll codes', () async {
    final engine = ScrollEngine();
    final input = MobileInput(engine, 's', enabled: true);
    expect(input.smoothScrollAvailable, isFalse);
    input.smoothScroll(const Offset(0, 120));
    await input.drain();
    expect(engine.sent, isEmpty);
  });

  testWidgets('a swipe on a smooth host follows the finger exactly', (
    tester,
  ) async {
    final engine = ScrollEngine();
    final input = MobileInput(
      engine,
      's',
      enabled: true,
      preciseScroll: () => true,
    );
    await tester.pumpWidget(surface(input));
    // Finger up 200 px with a little sideways wobble: vertical only.
    await swipe(tester, const Offset(400, 400), const Offset(1, -20), 10);
    await input.drain();
    final wheel = engine.sent.where((e) => e.$1 == 3).toList();
    expect(wheel.every((e) => e.$2 == 2), isTrue);
    expect(wheel.fold<int>(0, (sum, e) => sum + e.$3), -(200 * 120 ~/ 24));

    // Finger right: content follows, so the host scrolls left.
    engine.sent.clear();
    await swipe(tester, const Offset(200, 300), const Offset(20, 0), 10);
    await input.drain();
    final sideways = engine.sent.where((e) => e.$1 == 3).toList();
    expect(sideways.every((e) => e.$2 == 3), isTrue);
    expect(sideways.fold<int>(0, (sum, e) => sum + e.$3), -(200 * 120 ~/ 24));
    await tester.pumpWidget(const SizedBox.shrink());
    input.dispose();
    await input.drain();
  });

  testWidgets('an older host scrolls sideways in whole notches', (
    tester,
  ) async {
    final engine = ScrollEngine();
    final input = MobileInput(engine, 's', enabled: true);
    await tester.pumpWidget(surface(input));
    await swipe(tester, const Offset(200, 300), const Offset(-20, 0), 10);
    await input.drain();
    final wheel = engine.sent.where((e) => e.$1 == 3).toList();
    expect(wheel, isNotEmpty);
    expect(wheel.every((e) => e.$2 == 1), isTrue);
    expect(wheel.fold<int>(0, (sum, e) => sum + e.$3), 200 ~/ 24);
    await tester.pumpWidget(const SizedBox.shrink());
    input.dispose();
    await input.drain();
  });
}
