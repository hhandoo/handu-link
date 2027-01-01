import 'dart:async';

import 'package:dartssh2/dartssh2.dart';

import '../../domain/entities/transfer.dart';
import '../ssh/ssh_connection.dart';
import 'transfer_failure.dart';

/// Why a running transfer was told to stop.
enum TransferStop { pause, cancel, shutdown }

/// Thrown out of a run that was stopped on purpose.
class TransferStopped implements Exception {
  const TransferStopped(this.why);
  final TransferStop why;
  @override
  String toString() => 'stopped (${why.name})';
}

/// One stretch of a transfer over one connection. Every request to the
/// server goes through [guard], so that stopping takes effect at once, also
/// when the server has gone silent and no reply will ever come.
class TransferRun {
  TransferRun(
    this.connection, {
    this.stallLimit = const Duration(seconds: 60),
    this.pingLimit = const Duration(seconds: 15),
  }) {
    unawaited(
      connection.closed.then((failure) {
        stop(
          connection.closedByUser
              ? TransferFailure(TransferFailureKind.disconnected, 'You disconnected from the server.')
              : TransferFailure(
                  TransferFailureKind.connectionLost,
                  'The connection was lost.',
                  detail: failure?.message,
                ),
        );
      }),
    );
    _watchdog = Timer.periodic(stallLimit ~/ 4, (_) => _checkStall());
  }

  final SshConnection connection;

  /// How long the server may leave requests unanswered, and then how long a
  /// ping, before the connection counts as dead. A connection whose network
  /// went away often reports nothing at all.
  final Duration stallLimit;
  final Duration pingLimit;

  late final SftpClient sftp;

  late final Timer _watchdog;
  final _pending = <Completer<void>>{};
  final _sinceReply = Stopwatch()..start();
  Object? _reason;
  bool _pinging = false;
  int _patient = 0;

  bool get isStopped => _reason != null;

  /// Throws the reason once the run was stopped.
  void check() {
    final r = _reason;
    if (r != null) throw r;
  }

  /// Ends the run: every waiting [guard] throws [reason], as does every
  /// later one.
  void stop(Object reason) {
    if (_reason != null) return;
    _reason = reason;
    _watchdog.cancel();
    for (final c in _pending.toList()) {
      if (!c.isCompleted) c.complete();
    }
  }

  void close() => _watchdog.cancel();

  /// Waits for [request], or until the run is stopped. A result that comes
  /// too late is given to [late], to close what was opened. A [patient] one
  /// may take long without the server counting as stalled.
  Future<T> guard<T>(Future<T> request, {void Function(T value)? late, bool patient = false}) async {
    if (_reason != null) {
      if (late != null) {
        request.then(late).ignore();
      } else {
        request.ignore();
      }
      check();
    }
    if (_pending.isEmpty) _sinceReply.reset();
    final stopped = Completer<void>();
    _pending.add(stopped);
    if (patient) _patient++;
    try {
      T? value;
      var arrived = false;
      await Future.any([
        request.then((v) {
          if (_reason != null) {
            late?.call(v);
          } else {
            arrived = true;
            value = v;
          }
        }),
        stopped.future,
      ]);
      if (!arrived) check();
      _sinceReply.reset();
      return value as T;
    } on Object {
      _sinceReply.reset();
      // A request that failed because the connection went away is told as
      // that, not as whatever the library made of it.
      check();
      rethrow;
    } finally {
      _pending.remove(stopped);
      if (patient) _patient--;
    }
  }

  void _checkStall() {
    if (_pinging || _reason != null || _patient > 0 || _pending.isEmpty || _sinceReply.elapsed < stallLimit) return;
    _pinging = true;
    unawaited(() async {
      try {
        await connection.client.ping().timeout(pingLimit);
        // The server lives, but its file server does not answer.
        if (_pending.isNotEmpty && _sinceReply.elapsed >= stallLimit) {
          stop(TransferFailure(TransferFailureKind.connectionLost, 'The server stopped answering file requests.'));
        }
      } on Object catch (e) {
        if (_pending.isEmpty || _sinceReply.elapsed < stallLimit) return;
        stop(TransferFailure(TransferFailureKind.connectionLost, 'The server stopped answering.', detail: '$e'));
        // Everything on this connection is stuck; ending it lets the others
        // that share it find out too.
        unawaited(connection.client.close());
      } finally {
        _pinging = false;
      }
    }());
  }
}
