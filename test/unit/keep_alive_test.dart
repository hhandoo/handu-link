import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/features/ssh/keep_alive.dart';

void main() {
  const interval = Duration(seconds: 10);
  var pings = <Completer<void>>[];
  var received = 0;
  var dead = 0;
  var latencies = <Duration?>[];

  KeepAlive start({Duration? every = interval}) {
    pings = [];
    received = dead = 0;
    latencies = [];
    final k = KeepAlive(
      ping: () {
        pings.add(Completer<void>());
        return pings.last.future;
      },
      received: () => received,
      onLatency: latencies.add,
      onDead: () => dead++,
      interval: every,
    );
    addTearDown(k.stop);
    return k;
  }

  /// The clock is the widget tester's.
  Future<void> ticks(WidgetTester tester, int n) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(interval);
    }
  }

  testWidgets('a server that answers is asked once per interval', (tester) async {
    final k = start();
    for (var i = 0; i < 5; i++) {
      pings.last.complete();
      received += 50;
      await ticks(tester, 1);
    }
    expect(pings, hasLength(6));
    expect(latencies.whereType<Duration>(), hasLength(5));
    expect(dead, 0);
    k.stop();
  });

  testWidgets('three intervals of silence end it, once', (tester) async {
    start();
    await ticks(tester, 2);
    expect(dead, 0);
    expect(latencies.last, isNull, reason: 'the last known round trip no longer holds');
    await ticks(tester, 5);
    expect(dead, 1);
    expect(pings, hasLength(1), reason: 'one request waits at a time');
  });

  testWidgets('a busy line whose answer is late is not dead', (tester) async {
    final k = start();
    for (var i = 0; i < 20; i++) {
      received += 32 * 1024;
      await ticks(tester, 1);
    }
    expect(dead, 0);
    k.stop();
  });

  testWidgets('off: one measurement, then silence', (tester) async {
    for (final off in [null, Duration.zero]) {
      start(every: off);
      pings.single.complete();
      await ticks(tester, 30);
      expect(pings, hasLength(1));
      expect(latencies, hasLength(1));
      expect(dead, 0);
    }
  });
}
