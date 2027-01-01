import 'dart:async';
import 'dart:ui' show KeyData, KeyEventDeviceType, KeyEventType;

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/platform/key_order.dart';

/// The platform's side, as the Linux embedder does it: a key that Dart did
/// not handle becomes text, and the text comes in later than the answer.
class _Platform {
  final happened = <String>[];
  final _textDue = <String>[];
  var handledKeys = {'Enter'};
  var silent = false;

  late final order = KeyOrder(
    onKeyData: (data) {
      happened.add('data ${data.character ?? 'synthesized'}');
      return false;
    },
    onMessage: (message) async {
      final key = (message! as Map)['key'] as String;
      final handled = handledKeys.contains(key);
      if (handled) happened.add('key $key');
      if (!handled && (message as Map)['type'] == 'keydown') _textDue.add(key);
      return {'handled': handled};
    },
    textArrived: () async {
      if (silent) return Completer<void>().future;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      for (final t in _textDue) {
        happened.add('text $t');
      }
      _textDue.clear();
    },
  );

  Future<Map<String, dynamic>> press(String key, {String type = 'keydown'}) {
    order.keyData(_data(key));
    return order.message({'type': type, 'key': key});
  }

  static KeyData _data(String? key, {bool synthesized = false}) => KeyData(
    timeStamp: Duration.zero,
    type: KeyEventType.down,
    physical: 1,
    logical: 1,
    character: key,
    synthesized: synthesized,
    deviceType: KeyEventDeviceType.keyboard,
  );
}

void main() {
  test('Enter waits for the text of the letters typed before it', () async {
    final p = _Platform();
    // All of them are there before the first is answered, as from fast hands.
    final answers = await Future.wait([
      for (final k in ['l', 's', 'Enter', 'x']) p.press(k),
    ]);
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(p.happened, [
      'data l', 'text l', //
      'data s', 'text s',
      'data Enter', 'key Enter',
      'data x', 'text x',
    ]);
    expect([for (final a in answers) a['handled']], [false, false, true, false]);
  });

  test('a key that was handled, and a key let go, hold nothing up', () async {
    final p = _Platform()..silent = true;
    await p.press('Enter');
    await p.press('l', type: 'keyup');
    await p.press('Enter').timeout(const Duration(milliseconds: 200));
    expect(p.happened.last, 'key Enter');
  });

  test('keys go on when the platform never says that the text is there', () async {
    final p = _Platform()..silent = true;
    unawaited(p.press('l'));
    expect(await p.press('Enter').timeout(const Duration(seconds: 3)), {'handled': true});
  });

  test('a handler that fails takes no other key with it', () async {
    final order = KeyOrder(
      onKeyData: (data) => data.character == 'bad' ? throw StateError('handler') : false,
      onMessage: (_) async => {'handled': true},
      textArrived: () async {},
    );
    order.keyData(_Platform._data('bad'));
    final failed = expectLater(order.message({'type': 'keydown', 'key': 'bad'}), throwsStateError);
    order.keyData(_Platform._data('l'));
    final next = order.message({'type': 'keydown', 'key': 'l'});
    await failed.timeout(const Duration(seconds: 1));
    expect(await next.timeout(const Duration(seconds: 1)), {'handled': true});
  });

  test('synthesized key data that stands alone needs no message', () async {
    final p = _Platform();
    expect(p.order.keyData(_Platform._data(null, synthesized: true)), isFalse);
    expect(p.happened, ['data synthesized']);
  });

  test('a handler that fails for synthesized data holds up no key behind it', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final before = Completer<Map<String, dynamic>>();
      final order = KeyOrder(
        onKeyData: (data) => data.synthesized ? throw StateError('handler') : false,
        onMessage: (m) async => m == 'first' ? before.future : {'handled': true},
        textArrived: () async {},
      );
      unawaited(order.message('first'));
      order.keyData(_Platform._data(null, synthesized: true));
      final next = order.message({'type': 'keydown', 'key': 'l'});
      before.complete({'handled': true});
      expect(await next.timeout(const Duration(seconds: 1)), {'handled': true});
    }, (e, _) => errors.add(e));
    expect(errors, [isStateError]);
  });

  test('a failure is the answer of its own key only', () async {
    final order = KeyOrder(
      onKeyData: (_) => false,
      onMessage: (m) async => m == null ? throw StateError('no key') : {'handled': true},
      textArrived: () async {},
    );
    final bad = order.message(null);
    final good = order.message({'type': 'keydown'});
    await expectLater(bad, throwsStateError);
    expect(await good, {'handled': true});
  });

  test('it comes after the handlers which the binding sets late', () async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    final dispatcher = binding.platformDispatcher;
    bool late(KeyData _) => false;
    // This binding does the same here, and must be done with it first.
    for (var i = 0; i < 1000 && dispatcher.onKeyData == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(dispatcher.onKeyData, isNotNull);
    dispatcher.onKeyData = null;
    var trips = 0;
    binding.defaultBinaryMessenger.setMockMessageHandler('handulink/key_order', (_) async {
      if (++trips == 3) dispatcher.onKeyData = late;
      return null;
    });
    await KeyOrder.install();
    expect(trips, 3);
    expect(dispatcher.onKeyData, isNotNull);
    expect(dispatcher.onKeyData == late, isFalse);
  }, testOn: 'linux');
}
