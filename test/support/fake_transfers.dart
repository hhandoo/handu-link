import 'dart:async';

import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/transfer_conflict.dart';
import 'package:handu_link/features/sftp/transfer_meter.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';

/// A queue that shows the tasks it is given and moves nothing, so that every
/// state can be looked at for as long as a test likes. Pausing, resuming and
/// the like only note that they were asked for.
class FakeTransfers extends TransferQueue {
  FakeTransfers(this.items);

  /// Newest first, as in the real one.
  final List<TransferTask> items;
  final calls = <String>[];

  /// What is at the destination of a file, by its path.
  final existing = <String, FileVersion>{};

  @override
  Future<FileVersion?> destinationOf(TransferTask task, TransferFile file) async => existing[file.path];

  void _call(String what, [TransferTask? t]) {
    calls.add(t == null ? what : '$what ${t.id}');
    notifyListeners();
  }

  void report() => notifyListeners();

  final _told = StreamController<TransferEvent>.broadcast();
  void emit(TransferEvent event) => _told.add(event);
  @override
  Stream<TransferEvent> get events => _told.stream;

  @override
  List<TransferTask> get tasks => List.unmodifiable(items);
  @override
  int get activeCount => items.where((t) => t.isActive).length;
  @override
  int get unfinishedCount => items.where((t) => !t.isFinished).length;
  @override
  double get totalRate => items.fold(0, (n, t) => n + (t.isActive ? t.bytesPerSecond : 0));

  @override
  Future<void> pause(TransferTask task) async => _call('pause', task);
  @override
  Future<void> pauseAll() async => _call('pauseAll');
  @override
  void resume(TransferTask task) => _call('resume', task);
  @override
  TransferTask? retry(TransferTask task) {
    _call('retry', task);
    return task;
  }

  @override
  Future<void> restart(TransferTask task) async => _call('restart', task);
  @override
  Future<void> cancel(TransferTask task, {bool keepPartial = false}) async =>
      _call(keepPartial ? 'cancelKeep' : 'cancel', task);
  @override
  Future<void> remove(TransferTask task, {bool keepPartial = false}) async => _call('remove', task);
  @override
  void clearCompleted() => _call('clearCompleted');
  @override
  void clearFailed() => _call('clearFailed');
  @override
  void clearFinished() => _call('clearFinished');
  @override
  void setPriority(TransferTask task, TransferPriority priority) {
    task.priority = priority;
    _call('priority ${priority.name}', task);
  }

  @override
  void move(TransferTask task, int index) {
    final order = waiting..remove(task);
    order.insert(index.clamp(0, order.length), task);
    for (final (i, t) in order.indexed) {
      t.position = i;
    }
    _call('move to $index', task);
  }

  @override
  void decideConflicts(TransferTask task, Map<TransferFile, TransferConflictPolicy> choices) {
    calls.add('decide ${task.id} ${choices.entries.map((e) => '${e.key.path}=${e.value.name}').join(',')}');
    notifyListeners();
  }
}

const _mb = 1024 * 1024;

/// A transfer in the state given, with its server saved.
TransferTask fakeTransfer(
  String name,
  TransferStatus status, {
  bool upload = true,
  bool folder = false,
  String server = 'web-1',
  int megabytes = 0,
  int doneMegabytes = 0,
  double? rate,
  Duration active = Duration.zero,
  TransferPhase phase = TransferPhase.none,
  TransferFailure? failure,
  bool canReconnect = true,
  int position = 0,
}) {
  final at = DateTime(2026, 1, 2, 10, 30);
  final t =
      TransferTask(
          id: name,
          direction: upload ? TransferDirection.upload : TransferDirection.download,
          localPath: '/home/me/$name',
          remotePath: '/srv/data/$name',
          isDirectory: folder,
          server: TransferServer(
            connectionId: server,
            label: server,
            host: '$server.example.com',
            port: 22,
            username: 'deploy',
          ),
          createdAt: at,
        )
        ..status = status
        ..phase = phase
        ..failure = failure
        ..canReconnect = canReconnect
        ..position = position
        ..totalBytes = megabytes * _mb
        ..transferredBytes = (status == TransferStatus.completed ? megabytes : doneMegabytes) * _mb
        ..filesLoaded = true
        ..planned = true;
  if (status != TransferStatus.queued) t.startedAt = at.add(const Duration(seconds: 1));
  if (t.isFinished) t.finishedAt = at.add(const Duration(minutes: 2));
  if (rate != null) {
    var now = Duration.zero;
    t.meter = TransferMeter(clock: () => now, before: active)..start();
    for (var i = 1; i <= 4; i++) {
      now = Duration(seconds: i);
      t.meter.add((rate * _mb).round());
    }
  } else {
    t.meter = TransferMeter(before: active);
  }
  return t;
}
