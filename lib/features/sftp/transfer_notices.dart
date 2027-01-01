import 'dart:async';

import '../../core/utilities/format.dart';
import '../../domain/entities/entities.dart';
import 'transfer_overview.dart';
import 'transfer_task.dart';

enum TransferNoticeTone { success, info, warning }

/// Something to tell the user about transfers, already in words.
class TransferNotice {
  const TransferNotice(this.tone, this.message, {this.hint, this.lostServer});
  final TransferNoticeTone tone;
  final String message;
  final String? hint;

  /// The address of the server whose loss this tells of.
  final String? lostServer;

  @override
  String toString() => hint == null ? message : '$message $hint';
}

/// Turns the events of the queue into few messages: what happens at about
/// the same time is told together, a connection that is lost over and over
/// is mentioned once in a while, and small files that follow each other are
/// told of when the last is done.
class TransferNotices {
  TransferNotices({
    required this.show,
    required this.isBusy,
    this.gather = const Duration(milliseconds: 800),
    this.quiet = const Duration(minutes: 2),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final void Function(TransferNotice notice) show;

  /// Whether transfers are running or waiting.
  final bool Function() isBusy;

  /// How long to wait for more of the same.
  final Duration gather;

  /// For how long the next loss of a server's connection is not mentioned.
  final Duration quiet;
  final DateTime Function() _clock;

  /// One that took this long is told of by itself, whatever else runs.
  static const longTransfer = Duration(seconds: 30);

  Timer? _timer;
  final _completed = <TransferTask>[];
  final _failed = <TransferTask>{};
  final _attention = <TransferTask>{};
  final _lost = <String, TransferTask>{};
  final _restored = <String, TransferTask>{};

  /// When the loss of a server was last mentioned, and those whose return
  /// is still to be.
  final _mentioned = <String, DateTime>{};
  final _awaited = <String>{};

  void add(TransferEvent event) {
    final task = event.task;
    final server = task.server.key;
    switch (event.kind) {
      case TransferEventKind.completed:
        _completed.add(task);
      case TransferEventKind.failed:
        _failed.add(task);
      case TransferEventKind.needsAttention:
        _attention.add(task);
      case TransferEventKind.connectionLost:
        final last = _mentioned[server];
        if (last != null && _clock().difference(last) < quiet) return;
        _lost[server] = task;
      case TransferEventKind.connectionRestored:
        if (!_awaited.contains(server) && !_lost.containsKey(server)) return;
        _restored[server] = task;
      // Told with the restored connection, or asked for by the user just now.
      case TransferEventKind.resumed:
      // The failure itself says so.
      case TransferEventKind.noSpace:
      case TransferEventKind.integrityFailed:
        return;
    }
    _timer ??= Timer(gather, _flush);
  }

  void _flush() {
    _timer = null;
    _flushConnections();
    if (_failed.isNotEmpty) {
      show(_failures(_failed.toList()));
      _failed.clear();
    }
    // Resumed or decided meanwhile: nothing left to say.
    final waiting = _attention.where(TransferOverview.needsUser).toList();
    _attention.clear();
    if (waiting.isNotEmpty) show(_needs(waiting));
    if (_completed.isEmpty) return;
    final now = isBusy() ? _completed.where((t) => t.meter.active >= longTransfer).toList() : _completed.toList();
    if (now.isNotEmpty) show(_done(now));
    _completed.removeWhere(now.contains);
    // The rest when the others are done; they may also be paused, which no
    // event tells.
    if (_completed.isNotEmpty) _timer = Timer(gather * 2, _flush);
  }

  void _flushConnections() {
    for (final MapEntry(key: server, value: task) in _lost.entries) {
      // Back already: no need to worry anyone.
      if (_restored.remove(server) != null) continue;
      _mentioned[server] = _clock();
      if (!task.isRecovering && task.status != TransferStatus.interrupted) continue;
      _awaited.add(server);
      show(
        TransferNotice(
          TransferNoticeTone.warning,
          'The connection to ${printable(task.server.label)} was lost.',
          hint: task.isRecovering
              ? 'What has arrived is kept. Transfers continue by themselves once it is back.'
              : 'What has arrived is kept. ${task.failure?.action ?? ''}'.trimRight(),
          lostServer: task.server.address,
        ),
      );
    }
    _lost.clear();
    for (final MapEntry(key: server, value: task) in _restored.entries) {
      if (!_awaited.remove(server)) continue;
      show(
        TransferNotice(
          TransferNoticeTone.success,
          'Connected to ${printable(task.server.label)} again. Transfers continue.',
        ),
      );
    }
    _restored.clear();
  }

  static TransferNotice _done(List<TransferTask> tasks) {
    if (tasks case [final t]) {
      final skipped = t.skippedNote;
      return TransferNotice(
        TransferNoticeTone.success,
        '${t.isUpload ? 'Uploaded' : 'Downloaded'} ${t.shownName} ${t.serverText}'
        '${skipped == null ? '' : ', $skipped'}.',
      );
    }
    final up = tasks.where((t) => t.isUpload).length;
    return TransferNotice(
      TransferNoticeTone.success,
      up == 0
          ? '${formatCount(tasks.length)} downloads completed.'
          : up == tasks.length
          ? '${formatCount(tasks.length)} uploads completed.'
          : '${formatCount(tasks.length)} transfers completed.',
    );
  }

  static TransferNotice _failures(List<TransferTask> tasks) {
    if (tasks case [final t]) {
      return TransferNotice(
        TransferNoticeTone.warning,
        '${t.isUpload ? 'Upload' : 'Download'} of ${t.shownName} failed: ${t.error ?? 'unknown error'}',
        hint: _orNull(t.failure?.action),
      );
    }
    final full = tasks.where((t) => t.failure?.kind == TransferFailureKind.noSpace).firstOrNull;
    return TransferNotice(
      TransferNoticeTone.warning,
      '${formatCount(tasks.length)} transfers failed.',
      hint: full?.error,
    );
  }

  static TransferNotice _needs(List<TransferTask> tasks) {
    final t = tasks.first;
    final same = tasks.every((o) => o.error == t.error);
    return TransferNotice(
      TransferNoticeTone.warning,
      tasks.length == 1
          ? '${t.shownName} needs you: ${t.error ?? t.phase.label}'
          : '${formatCount(tasks.length)} transfers need you${same && t.error != null ? ': ${t.error}' : '.'}',
      hint: tasks.length == 1 || same ? _orNull(t.failure?.action) : null,
    );
  }

  static String? _orNull(String? s) => s == null || s.isEmpty ? null : s;

  void dispose() => _timer?.cancel();
}
