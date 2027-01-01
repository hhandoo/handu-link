import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart';

import 'platform_info.dart';

/// Hands on one key at a time, each only after the text of the one before.
///
/// On Linux a letter makes a round trip: its key event goes to Dart, back to
/// the input method, and comes in again as text. Enter acts on its key event
/// at once. Typed fast, Enter overtook the letters before it, and the shell
/// ran the first part of a command.
class KeyOrder {
  KeyOrder({required this.onKeyData, required this.onMessage, required this.textArrived});

  /// Where keys go on to: the framework's own handlers.
  final bool Function(KeyData) onKeyData;
  final Future<Map<String, dynamic>> Function(Object? message) onMessage;

  /// Completes when what the last answer led to on the platform's side has
  /// arrived.
  final Future<void> Function() textArrived;

  /// A key press is some key data and then one message, which is answered.
  final _data = <KeyData>[];
  final _waiting = Queue<Future<void> Function()>();
  bool _busy = false;

  /// Only Linux: elsewhere the text does not come with the answer to its key.
  static Future<void> install() async {
    if (!PlatformInfo.isLinux) return;
    final binding = ServicesBinding.instance;
    final dispatcher = binding.platformDispatcher;
    // Nothing listens on this channel, and the engine says so in its turn.
    Future<void> trip() async => binding.defaultBinaryMessenger.send('handulink/key_order', null);
    // The binding sets its handlers once the platform told it which keys are
    // down, and would replace ours.
    while (dispatcher.onKeyData == null) {
      await trip();
    }
    // Both handlers are what the binding itself uses; there is no other way
    // to the keys before the framework has them.
    // ignore: deprecated_member_use
    final manager = binding.keyEventManager;
    final order = KeyOrder(
      // ignore: deprecated_member_use
      onKeyData: manager.handleKeyData,
      // ignore: deprecated_member_use
      onMessage: manager.handleRawKeyMessage,
      // The engine gives an answered key to the input method, and sends the
      // text, before it looks at the next message.
      textArrived: trip,
    );
    dispatcher.onKeyData = order.keyData;
    SystemChannels.keyEvent.setMessageHandler(order.message);
  }

  bool keyData(KeyData data) {
    if (data.synthesized && _data.isEmpty) {
      // It may stand alone, with no message to follow.
      _add(() async => onKeyData(data));
    } else {
      _data.add(data);
    }
    return false;
  }

  Future<Map<String, dynamic>> message(Object? message) {
    final data = [..._data];
    _data.clear();
    final answer = Completer<Map<String, dynamic>>();
    _add(() async {
      var handled = true;
      try {
        data.forEach(onKeyData);
        final reply = await onMessage(message);
        handled = reply['handled'] == true;
        answer.complete(reply);
      } catch (e, st) {
        answer.completeError(e, st);
      }
      if (handled || message is! Map || message['type'] != 'keydown') return;
      // The answer leaves in a microtask; the question must come after it.
      await Future<void>.delayed(Duration.zero);
      // A key that hangs is worse than one out of order.
      await textArrived().timeout(const Duration(seconds: 1), onTimeout: () {});
    });
    return answer.future;
  }

  void _add(Future<void> Function() step) {
    _waiting.add(step);
    if (!_busy) unawaited(_run());
  }

  Future<void> _run() async {
    _busy = true;
    try {
      while (_waiting.isNotEmpty) {
        try {
          await _waiting.removeFirst()();
        } catch (e, st) {
          // Reported, and the keys after it go on.
          Zone.current.handleUncaughtError(e, st);
        }
      }
    } finally {
      _busy = false;
    }
  }
}
