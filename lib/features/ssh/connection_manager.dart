import 'dart:async';

import 'package:logging/logging.dart';

import '../../core/errors/app_exception.dart';
import '../../core/logging/app_logger.dart';
import '../../domain/entities/activity_event.dart';
import '../../domain/entities/connection_settings.dart';
import '../../domain/interfaces/repositories.dart';
import '../activity/activity_recorder.dart';
import 'ssh_connection.dart';
import 'ssh_connector.dart';
import 'ssh_interaction.dart';
import 'ssh_target.dart';

final _log = Logger('ssh.manager');

/// Registry of live SSH connections.
///
/// Terminals, SFTP and port forwarding obtain connections here. A profile
/// can have several connections (each "Connect" opens a fresh one, like
/// separate `ssh` invocations); features that only need *a* connection
/// (SFTP, forwards, split panes) reuse an existing one via [shared].
class ConnectionManager {
  ConnectionManager({required this.connector, required this.history, required this.connections, this.activity});

  final SshConnector connector;
  final SessionHistoryRepository history;
  final ConnectionRepository connections;

  /// Records disconnections in the local activity history.
  final ActivityRecorder? activity;

  final _active = <String, SshConnection>{};
  final _changes = StreamController<List<SshConnection>>.broadcast();
  final _pending = <String, _SharedAttempt>{};

  /// Ids of the connections [shared] opened.
  final _pooled = <String>{};

  /// Whether [connection] was opened with [connect] by itself, as terminals
  /// do, and not for SFTP, a forward or the app's own commands.
  bool openedForTerminal(SshConnection connection) => !_pooled.contains(connection.id);

  List<SshConnection> get active => List.unmodifiable(_active.values);
  Stream<List<SshConnection>> get changes => _changes.stream;

  SshConnection? byId(String id) => _active[id];

  /// A live connection for [target]'s profile that goes where [target] goes
  /// now, the same way. One opened before the profile was edited does not
  /// count: file changes and commands would reach the old server, or reach
  /// it directly when a proxy has been chosen since.
  ///
  /// A connection with agent forwarding is never shared: it belongs to the
  /// terminal that opened it.
  SshConnection? existingFor(SshTarget target) {
    if (target.agentForwarding != AgentForwarding.off) return null;
    return _active.values
        .where(
          (c) =>
              c.target.profileId == target.profileId &&
              c.isConnected &&
              c.target.agentForwarding == AgentForwarding.off &&
              sameRoute(c.target, target),
        )
        .firstOrNull;
  }

  /// Same servers and accounts through the same jump hosts, and the same
  /// proxy, agent forwarding, environment variables and agent key on every
  /// hop ([SshTarget.routeFingerprint]). Keys and passwords may differ:
  /// reusing such a connection reaches the same place the same way.
  static bool sameRoute(SshTarget a, SshTarget b) => a.routeFingerprint == b.routeFingerprint;

  Future<SshConnection> connect(
    SshTarget target,
    SshInteraction interaction, {
    ConnectCancellation? cancellation,
    ConnectProgress? onProgress,
  }) => _connect(target, interaction, cancellation: cancellation, onProgress: onProgress);

  Future<SshConnection> _connect(
    SshTarget target,
    SshInteraction interaction, {
    ConnectCancellation? cancellation,
    ConnectProgress? onProgress,
    bool pooled = false,
  }) async {
    final connection = await connector.connect(target, interaction, cancellation: cancellation, onProgress: onProgress);
    if (pooled) _pooled.add(connection.id);
    _register(connection);
    if (target.profileId != null) {
      await connections.recordConnected(target.profileId!, DateTime.now());
    }
    return connection;
  }

  /// Returns a live connection for the target's profile, connecting if none
  /// goes where the target goes. Concurrent callers share one attempt.
  ///
  /// Shared connections serve SFTP, port forwards and the app's own
  /// commands, none of which need agent forwarding or environment
  /// variables: they connect without them, so the server never gets the
  /// agent through a connection the user did not open a terminal on.
  ///
  /// [cancellation] ends only this caller's wait; the attempt itself ends
  /// once nobody waits for it any more.
  Future<SshConnection> shared(
    SshTarget target,
    SshInteraction interaction, {
    ConnectCancellation? cancellation,
    ConnectProgress? onProgress,
  }) {
    if (cancellation?.isCancelled ?? false) return Future.error(_SharedAttempt.cancelled());
    final pooled = target.withoutSessionOptions();
    final profileId = pooled.profileId;
    if (profileId != null) {
      final existing = existingFor(pooled);
      if (existing != null) return Future.value(existing);
      final pending = _pending[profileId];
      if (pending != null && sameRoute(pending.target, pooled)) return pending.wait(cancellation);
    }
    final whole = ConnectCancellation();
    final attempt = _SharedAttempt(
      pooled,
      whole,
      _connect(pooled, interaction, cancellation: whole, onProgress: onProgress, pooled: true),
    );
    if (profileId != null) {
      _pending[profileId] = attempt;
      void over() {
        if (identical(_pending[profileId], attempt)) _pending.remove(profileId);
      }

      attempt.connection.whenComplete(over).ignore();
      // Whoever comes next begins anew.
      whole.onCancel(over);
    }
    return attempt.wait(cancellation);
  }

  void _register(SshConnection connection) {
    _active[connection.id] = connection;
    _emit();
    connection.closed.then((failure) async {
      _active.remove(connection.id);
      _pooled.remove(connection.id);
      _emit();
      final target = connection.target;
      final lost = connection.closedByUser ? null : failure;
      await activity?.record(
        ActivityCategory.connection,
        lost != null ? 'connection_lost' : 'disconnect',
        outcome: lost != null ? ActivityOutcome.failure : ActivityOutcome.info,
        summary: lost != null
            ? 'Lost the connection to ${target.label}: ${lost.message}'
            : 'Disconnected from ${target.label}',
        connectionId: target.profileId,
        target: '${target.username}@${target.host}',
        duration: DateTime.now().difference(connection.connectedAt),
      );
      final historyId = connection.historyId;
      if (historyId != null) {
        try {
          await history.finish(historyId, DateTime.now());
        } on Object catch (e) {
          _log.warn('Could not record session end', error: e);
        }
      }
    }).ignore();
  }

  Future<void> disconnect(String connectionId) async => _active[connectionId]?.close();

  Future<void> disconnectAll() async {
    await Future.wait(_active.values.toList().map((c) => c.close()));
  }

  /// Ends every connection when the app quits, waiting for no server.
  Future<void> shutdownAll() async {
    await Future.wait(_active.values.toList().map((c) => c.shutdown()));
  }

  void _emit() {
    if (!_changes.isClosed) _changes.add(active);
  }

  Future<void> dispose() async {
    await disconnectAll();
    await _changes.close();
  }
}

/// A connection being opened for all who asked for the same one meanwhile.
class _SharedAttempt {
  _SharedAttempt(this.target, this._whole, this.connection);

  final SshTarget target;
  final ConnectCancellation _whole;
  final Future<SshConnection> connection;
  int _waiting = 0;

  static AppException cancelled() => AppException(FailureKind.cancelled, 'Connection cancelled.');

  Future<SshConnection> wait(ConnectCancellation? cancellation) {
    _waiting++;
    if (cancellation == null) return connection;
    final result = Completer<SshConnection>();
    connection.then(
      (c) => result.isCompleted ? null : result.complete(c),
      onError: (Object e, StackTrace st) => result.isCompleted ? null : result.completeError(e, st),
    );
    cancellation.onCancel(() {
      if (result.isCompleted) return;
      result.completeError(cancelled());
      if (--_waiting == 0) _abandon();
    });
    return result.future;
  }

  void _abandon() {
    _whole.cancel();
    // Too late to stop it: nobody is there to use or to close it.
    connection.then((c) async {
      c.retain();
      await Future<void>.delayed(Duration.zero);
      await c.release();
    }).ignore();
  }
}
