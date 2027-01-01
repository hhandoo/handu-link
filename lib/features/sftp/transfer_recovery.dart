import 'dart:async';

import '../../core/logging/app_logger.dart';
import '../../domain/protocols/reconnect_policy.dart';
import '../ssh/ssh_connection.dart';
import '../ssh/ssh_connector.dart';
import 'transfer_connections.dart';
import 'transfer_job.dart';
import 'transfer_queue.dart';

/// Gets the connections of interrupted transfers back, one server at a time
/// and each on its own: wait, connect, sign in, open SFTP, and hand the
/// transfers back to the queue, which checks the partial files and goes on.
///
/// Attempts follow [ReconnectPolicy]. They never ask anything: as soon as
/// one would need the user, they stop, and the transfers say what is needed.
class TransferRecovery {
  TransferRecovery(this._queue);

  final TransferQueue _queue;
  final _servers = <String, _Server>{};

  /// Starts to recover the server of [task], whose connection has dropped,
  /// if the settings say so and the app can. Returns whether [task] is the
  /// first to have lost it.
  bool begin(TransferTask task) {
    final settings = _queue.settings;
    final known = _servers[task.server.key];
    if (known != null && known.tasks.isNotEmpty) {
      known.tasks.add(task);
      _show(known, [task]);
      return false;
    }
    if (!settings.autoReconnect || !settings.autoResume || _queue.connections == null) return true;
    if (!task.server.isSaved && task.openConnection == null) {
      task.failure = TransferFailure(
        TransferFailureKind.connectionLost,
        'The connection was lost. It is not a saved one, so the app cannot open it again by itself.',
        action: 'Connect to ${task.server.address} again to continue.',
      );
      _queue.recoveryChanged(task);
      return true;
    }
    final server = known ?? (_servers[task.server.key] = _Server());
    server.tasks.add(task);
    // Only its file server ended: kept open meanwhile, also when nobody else
    // uses it.
    server.held ??= task.openConnection?..retain();
    _schedule(server, null);
    return true;
  }

  /// Connects for [task] at once: because the user wants it to go on
  /// ([attended], with dialogs), or as part of starting the app.
  void connectNow(TransferTask task, {bool attended = true}) {
    if (_queue.connections == null) {
      _stop([task], TransferFailure(TransferFailureKind.notSaved, 'The connection to the server is gone.'));
      return;
    }
    final server = _servers[task.server.key] ??= _Server();
    server.tasks.add(task);
    if (server.connecting) return _show(server, [task]);
    if (attended) server.attempt = 0;
    server.timer?.cancel();
    unawaited(_attempt(server, attended: attended));
  }

  /// [task] no longer waits: paused, cancelled or connected.
  void leave(TransferTask task) {
    final server = _servers[task.server.key];
    if (server == null || !server.tasks.remove(task) || server.tasks.isNotEmpty) return;
    server.stop();
    // An attempt may still be ending: whoever resumes meanwhile begins a new
    // one instead of sharing its fate.
    _servers.remove(task.server.key);
  }

  /// Whether a connection is being opened for [task] right now.
  bool isConnecting(TransferTask task) {
    final server = _servers[task.server.key];
    return server != null && server.connecting && server.tasks.contains(task);
  }

  /// Bytes move again on the server of [task]: the next drop is a new one.
  void succeeded(TransferTask task) {
    if (_servers.isEmpty) return;
    final server = _servers[task.server.key];
    if (server != null && server.tasks.isEmpty && !server.connecting) _servers.remove(task.server.key);
  }

  void stopAll() {
    for (final s in _servers.values) {
      s.tasks.clear();
      s.stop();
    }
    _servers.clear();
  }

  void _schedule(_Server server, TransferFailure? failure) {
    final settings = _queue.settings;
    final policy = ReconnectPolicy(
      maxAttempts: settings.reconnectAttempts,
      initialDelay: settings.reconnectDelay,
      maxDelay: settings.reconnectDelay > const Duration(minutes: 1)
          ? settings.reconnectDelay
          : const Duration(minutes: 1),
    );
    server.attempt++;
    final delay = settings.autoReconnect && settings.autoResume ? policy.delayBefore(server.attempt) : null;
    if (delay == null) {
      final tried = server.attempt - 1;
      return _giveUp(
        server,
        TransferFailure(
          TransferFailureKind.connectionLost,
          tried > 1 ? 'Could not reconnect after $tried attempts.' : 'Could not reconnect.',
          action: 'Check the network and the server, then resume.',
          detail: failure?.detail ?? failure?.message,
        ),
      );
    }
    server
      ..phase = TransferPhase.waitingToReconnect
      ..until = DateTime.now().add(delay)
      ..timer = Timer(delay, () => unawaited(_attempt(server, attended: false)));
    _show(server, server.tasks);
  }

  Future<void> _attempt(_Server server, {required bool attended}) async {
    if (server.connecting || server.tasks.isEmpty) return;
    server
      ..connecting = true
      ..until = null
      ..cancellation = ConnectCancellation(
        onStage: (stage) {
          if (stage == SshConnectStage.authenticating) _setPhase(server, TransferPhase.authenticating);
        },
      );
    _setPhase(server, TransferPhase.reconnecting);
    // One the user has just agreed to goes first: it may lead somewhere the
    // others must not follow.
    final first = server.tasks.where((t) => t.serverAccepted).firstOrNull ?? server.tasks.first;
    final began = first.server;
    final accepted = first.serverAccepted;
    SshConnection? connection;
    TransferFailure? failure;
    try {
      connection =
          _queue.connections!.live(began) ??
          await _queue.connections!.open(
            began,
            attended: attended,
            accepted: accepted,
            cancellation: server.cancellation,
          );
      // Kept open here until the transfers have it, and closed if they have
      // all been cancelled meanwhile.
      connection.retain();
      _setPhase(server, TransferPhase.restoringSftp);
      await connection.transferSftp().timeout(const Duration(seconds: 30));
    } on Object catch (e) {
      failure = TransferFailure.from(e, direction: first.direction);
      transferLog.warn(
        'Reconnecting for transfers failed',
        error: failure.message,
        context: {'attempt': server.attempt, 'attended': attended},
      );
    } finally {
      server
        ..connecting = false
        ..cancellation = null;
    }
    if (server.tasks.isNotEmpty) {
      if (failure == null) {
        _handBack(server, connection!);
      } else if (failure.kind == TransferFailureKind.serverChanged) {
        _leaveBehind(server, began, failure);
      } else if (failure.isConnectionLoss || failure.kind == TransferFailureKind.timeout) {
        _schedule(server, failure);
      } else {
        _giveUp(server, failure);
      }
    }
    server.release();
    if (connection != null) unawaited(connection.release());
    // Left over from a record that was changed while they waited.
    if (server.tasks.isNotEmpty && server.timer?.isActive != true) unawaited(_attempt(server, attended: attended));
  }

  /// Queues the transfers of [server] again over [connection]. The saved
  /// record may have been changed between two of them, so each is held
  /// against the server it began on.
  void _handBack(_Server server, SshConnection connection) {
    final now = TransferTask.serverOf(connection);
    final waiting = server.tasks.toList();
    server.tasks.clear();
    final same = <TransferTask>[];
    for (final task in waiting) {
      final moved = task.serverAccepted ? null : serverMoved(task.server, now);
      if (moved == null) {
        same.add(task);
      } else {
        _stop([task], moved);
        _queue.recoveryEvent(TransferEventKind.needsAttention, task);
      }
    }
    if (same.isEmpty) return;
    _queue.recoveryEvent(TransferEventKind.connectionRestored, same.first);
    for (final task in same) {
      _queue.requeue(task, connection);
    }
  }

  /// The saved record no longer leads to where transfers [began]: they stop,
  /// others of [server] may still go on.
  void _leaveBehind(_Server server, TransferServer began, TransferFailure failure) {
    final left = server.tasks.where((t) => !t.serverAccepted && serverMoved(began, t.server) == null).toList();
    server.tasks.removeAll(left);
    if (server.tasks.isEmpty) server.attempt = 0;
    _stop(left, failure);
    if (left.isNotEmpty) _queue.recoveryEvent(TransferEventKind.needsAttention, left.first);
  }

  void _giveUp(_Server server, TransferFailure failure) {
    final tasks = server.tasks.toList();
    server.tasks.clear();
    server
      ..attempt = 0
      ..release();
    _stop(tasks, failure);
    if (tasks.isNotEmpty) _queue.recoveryEvent(TransferEventKind.needsAttention, tasks.first);
  }

  void _stop(List<TransferTask> tasks, TransferFailure failure) {
    for (final task in tasks) {
      task
        ..failure = failure
        ..phase = TransferPhase.needsAttention
        ..retryAt = null;
      _queue.recoveryChanged(task);
    }
  }

  void _setPhase(_Server server, TransferPhase phase) {
    server.phase = phase;
    _show(server, server.tasks);
  }

  void _show(_Server server, Iterable<TransferTask> tasks) {
    for (final task in tasks.toList()) {
      task
        ..phase = server.phase
        ..retryAt = server.until
        ..reconnectAttempt = server.attempt
        ..reconnectAttempts = _queue.settings.reconnectAttempts;
      _queue.recoveryChanged(task);
    }
  }
}

/// A server whose transfers wait for a connection.
class _Server {
  final tasks = <TransferTask>{};
  TransferPhase phase = TransferPhase.connectionLost;

  /// Attempts since bytes last moved.
  int attempt = 0;
  DateTime? until;
  Timer? timer;
  bool connecting = false;
  ConnectCancellation? cancellation;

  /// The connection that dropped, when it lives on without its SFTP.
  SshConnection? held;

  void release() {
    final connection = held;
    held = null;
    if (connection != null) unawaited(connection.release());
  }

  void stop() {
    timer?.cancel();
    cancellation?.cancel();
    release();
  }
}
