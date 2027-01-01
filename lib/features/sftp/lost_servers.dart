import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import 'transfer_queue.dart';

/// Makes one message of a server whose connection was lost, whoever noticed
/// it: its terminals, the file browser or its transfers. Each has its own
/// connection or shares one, so they find out one after the other.
///
/// The transfers know most (that nothing is gone, and that they go on by
/// themselves), so with any under way the others leave the word to them.
class LostServers {
  LostServers({required this.hasTransfers});

  /// Whether transfers with the server at this address are under way.
  final bool Function(String address) hasTransfers;

  /// For how long the same loss may still be noticed elsewhere.
  static const same = Duration(seconds: 5);

  /// How long the transfers may take to say it: a little more than they
  /// gather for.
  static const wait = Duration(milliseconds: 1500);

  final _told = <String, Timer>{};
  final _held = <String, ({Timer timer, int terminals})>{};

  /// A terminal or the file browser lost the server at [address] and would
  /// [show] its own message.
  void lost(String address, void Function() show, {bool terminal = false}) {
    final key = address.toLowerCase();
    if (_told.containsKey(key)) return;
    final held = _held[key];
    if (held != null) {
      _held[key] = (timer: held.timer, terminals: held.terminals + (terminal ? 1 : 0));
      return;
    }
    if (!hasTransfers(address)) {
      _tell(key);
      return show();
    }
    final timer = Timer(wait, () {
      _held.remove(key);
      _tell(key);
      show();
    });
    _held[key] = (timer: timer, terminals: terminal ? 1 : 0);
  }

  /// The transfers tell of the loss now. Returns how many terminals were
  /// waiting to.
  int tellOfTransfers(String address) {
    final key = address.toLowerCase();
    final held = _held.remove(key);
    held?.timer.cancel();
    _tell(key);
    return held?.terminals ?? 0;
  }

  void _tell(String key) {
    _told.remove(key)?.cancel();
    _told[key] = Timer(same, () => _told.remove(key));
  }

  void dispose() {
    for (final t in _told.values) {
      t.cancel();
    }
    for (final h in _held.values) {
      h.timer.cancel();
    }
  }
}

final lostServersProvider = Provider<LostServers>((ref) {
  final servers = LostServers(
    hasTransfers: (address) => ref
        .read(transferQueueProvider)
        .tasks
        .any(
          (t) =>
              t.server.address.toLowerCase() == address.toLowerCase() &&
              (t.status == TransferStatus.running || t.isRecovering),
        ),
  );
  ref.onDispose(servers.dispose);
  return servers;
});
