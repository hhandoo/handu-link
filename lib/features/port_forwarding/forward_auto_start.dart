import 'dart:async';

import 'package:logging/logging.dart';

import '../../core/logging/app_logger.dart';
import '../../domain/entities/port_forward_rule.dart';
import '../ssh/ssh_connection.dart';
import 'forwarding_service.dart';

final _log = Logger('forwarding');

/// Starts forwards when a connection to their server opens: the rules marked
/// "start automatically" when a terminal connects, and those that were
/// running when the server's connection was lost, whatever connects again.
class ForwardAutoStarter {
  ForwardAutoStarter({required this._rules, required this._service, required this._openedForTerminal});

  /// Reads the saved rules now. Not a provider's last value: nothing may be
  /// watching it, and then it never loads.
  final Future<List<PortForwardRule>> Function() _rules;
  final ForwardingService Function() _service;

  /// Whether the user opened the connection for a terminal, rather than the
  /// app for files, a forward or its own commands.
  final bool Function(SshConnection connection) _openedForTerminal;
  final _seen = <String>{};
  bool _disposed = false;

  /// Starts nothing any more.
  void dispose() => _disposed = true;

  /// Takes the open connections, at every change.
  Future<void> update(List<SshConnection> connections) async {
    final live = connections.where((c) => c.isConnected).toList();
    _seen.retainAll(live.map((c) => c.id).toSet());
    final fresh = live.where((c) => _seen.add(c.id)).toList();
    for (final connection in fresh) {
      if (_disposed) return;
      await _start(connection);
    }
  }

  Future<void> _start(SshConnection connection) async {
    final profileId = connection.target.profileId;
    if (profileId == null) return;
    final List<PortForwardRule> rules;
    try {
      rules = await _rules();
    } on Object catch (e) {
      _log.warn('Could not read the forwarding rules to start', error: e);
      return;
    }
    if (_disposed) return;
    final service = _service();
    final terminal = _openedForTerminal(connection);
    for (final rule in rules) {
      if (rule.connectionId != profileId) continue;
      if (!(rule.autoStart && terminal) && !service.wasLost(rule.id)) continue;
      if (_disposed || !connection.isConnected) return;
      if (service.isRunning(rule.id)) continue;
      try {
        await service.start(rule, connection);
      } on Object catch (e) {
        // The rule shows it as failed, with the reason.
        _log.warn('Auto-start forward failed', error: e);
      }
    }
  }
}
