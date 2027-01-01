import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../core/logging/app_logger.dart';
import '../../core/platform/local_files.dart';
import '../../core/security/path_guard.dart';
import '../../core/security/private_files.dart';
import '../../domain/entities/entities.dart';
import '../../domain/interfaces/repositories.dart';
import '../activity/activity_recorder.dart';
import '../ssh/ssh_connection.dart';
import 'remote_fs.dart';
import 'transfer_conflict.dart';
import 'transfer_connections.dart';
import 'transfer_download.dart';
import 'transfer_failure.dart';
import 'transfer_job.dart';
import 'transfer_overview.dart';
import 'transfer_partial.dart';
import 'transfer_recovery.dart';
import 'transfer_run.dart';
import 'transfer_settings.dart';
import 'transfer_store.dart';
import 'transfer_task.dart';
import 'transfer_upload.dart';

export '../../domain/entities/transfer.dart';
export 'transfer_failure.dart';
export 'transfer_settings.dart';
export 'transfer_task.dart';

/// The uploads and downloads of the app: which run, which wait, and what
/// becomes of those that are stopped.
///
/// Files are copied in chunks (never held in memory whole) to a partial file
/// beside the destination, which takes its place only when complete. What
/// has arrived is kept when a transfer is paused, its connection drops, or
/// the app ends, and copying goes on from there: see [DownloadJob] and
/// [UploadJob]. Dropped connections are opened again by [TransferRecovery].
///
/// With a repository the queue survives a restart; see [restore].
class TransferQueue extends ChangeNotifier implements TransferHost {
  TransferQueue({
    int maxConcurrent = 2,
    TransferSettings? settings,
    this.activity,
    this.maxDepth = 64,
    this.maxEntries = 100000,
    p.Context? localContext,
    bool? keepPrivateModes,
    TransferRepository? repository,
    this.connections,
    Future<int?> Function(String dir)? freeSpace,
    this.historyLimit = 200,
    this.stallLimit = const Duration(seconds: 60),
    this.pingLimit = const Duration(seconds: 15),
  }) : _settings = settings ?? TransferSettings(maxConcurrent: maxConcurrent.clamp(1, 8)),
       _store = TransferStore(repository),
       _freeSpace = freeSpace ?? LocalFileAttributes.freeSpace,
       localContext = localContext ?? p.context,
       keepPrivateModes = keepPrivateModes ?? PrivateFiles.applies {
    _recovery = TransferRecovery(this);
    _connectionChanges = connections?.changes.listen((_) => _onConnectionsChanged());
  }

  @override
  final p.Context localContext;
  @override
  final bool keepPrivateModes;

  /// How deep a folder transfer may go below the folder being copied.
  @override
  final int maxDepth;

  /// How many files and folders a folder transfer may hold in all.
  @override
  final int maxEntries;

  /// How many finished transfers are remembered; the oldest go first.
  final int historyLimit;

  /// See [TransferRun.stallLimit].
  final Duration stallLimit;
  final Duration pingLimit;

  /// Opens connections again; null leaves that to the user.
  final TransferConnections? connections;

  /// Records finished transfers in the local activity history.
  final ActivityRecorder? activity;

  final Future<int?> Function(String dir) _freeSpace;
  final TransferStore _store;
  late final TransferRecovery _recovery;
  StreamSubscription<void>? _connectionChanges;

  /// Newest first.
  final _tasks = <TransferTask>[];

  /// Those of [_tasks] by [_placeOf]. Whoever picks a whole folder adds tens
  /// of thousands at once, and each looks for one like itself.
  final _byPlace = <(String, String), Set<TransferTask>>{};
  int _lastPosition = 0;

  /// Cancelled and off the list, with something left on their server.
  final _toDiscard = <TransferTask>[];
  final _runs = <TransferTask, (TransferRun?, Completer<void>)>{};

  /// Cancelled ones that are still stopping and removing their partial files.
  final _ending = <TransferTask, Future<void>>{};

  /// Tasks that count as users of their connection, which stays open for
  /// them.
  final _holding = <TransferTask, SshConnection>{};
  final _events = StreamController<TransferEvent>.broadcast();
  Timer? _notifyTimer;
  bool _notifying = false;
  bool _closing = false;
  bool _disposed = false;
  static const _uuid = Uuid();

  TransferSettings _settings;

  /// How transfers run. A change takes effect at once: raising a limit
  /// starts waiting transfers, lowering it lets running ones finish.
  TransferSettings get settings => _settings;
  set settings(TransferSettings value) {
    _settings = value;
    _pump();
  }

  int get maxConcurrent => _settings.maxConcurrent;
  set maxConcurrent(int value) => settings = _settings.copyWith(maxConcurrent: value.clamp(1, 8));

  bool _isLoading = false;
  bool _loadFailed = false;

  /// The transfers of the last session are being loaded.
  bool get isLoading => _isLoading;

  /// They could not be; see the log.
  bool get loadFailed => _loadFailed;

  int _uploadsCompleted = 0;
  int _downloadsCompleted = 0;

  /// How many uploads have completed since the queue was made. It only grows,
  /// so a listener can tell a new completion from a cleared list.
  int get uploadsCompleted => _uploadsCompleted;

  /// How many downloads have completed since the queue was made.
  int get downloadsCompleted => _downloadsCompleted;

  /// What happens to transfers, for notifications.
  Stream<TransferEvent> get events => _events.stream;

  List<TransferTask> get tasks => List.unmodifiable(_tasks);
  List<TransferTask> get active => _tasks.where((t) => t.isActive).toList();
  int get activeCount => _tasks.where((t) => t.isActive).length;

  /// Transfers that are not over: waiting, running, paused or interrupted.
  int get unfinishedCount => _tasks.where((t) => !t.isFinished).length;

  /// All of them as sections show them: waiting ones in the order they will
  /// start, finished ones with the latest first, others as they were added.
  List<TransferTask> inSection(TransferSection section) {
    if (section == TransferSection.queued) return waiting;
    final found = tasks.where((t) => TransferSection.of(t) == section).toList();
    if (found.isEmpty || !found.first.isFinished) return found.reversed.toList();
    DateTime end(TransferTask t) => t.finishedAt ?? t.updatedAt;
    return found..sort((a, b) => end(b).compareTo(end(a)));
  }

  /// Waiting transfers in the order they will start.
  List<TransferTask> get waiting => tasks.where((t) => t.status == TransferStatus.queued).toList()..sort(_order);

  static int _order(TransferTask a, TransferTask b) {
    final byPriority = b.priority.value.compareTo(a.priority.value);
    return byPriority != 0 ? byPriority : a.position.compareTo(b.position);
  }

  /// Combined throughput of running transfers, bytes per second.
  double get totalRate =>
      _tasks.where((t) => t.status == TransferStatus.running).fold(0.0, (sum, t) => sum + t.bytesPerSecond);

  // ------------------------------------------------------------- adding

  /// Adds a transfer and starts it when its turn comes. [connection] stays
  /// open until it is over.
  ///
  /// [conflict] says what happens to files that are at the destination
  /// already. The default is for callers that have asked the user: what is
  /// there now is replaced, but nothing that appears later. The rest of how
  /// it is done comes from [settings], or from [options].
  ///
  /// Adding what is already waiting or running returns that transfer, unless
  /// [join] is false: then it follows once the other is over.
  TransferTask enqueue({
    required TransferDirection direction,
    required String localPath,
    required String remotePath,
    required bool isDirectory,
    required SshConnection connection,
    bool? preserveTimestamps,
    TransferConflictPolicy? conflict,
    TransferOptions? options,
    TransferPriority priority = TransferPriority.normal,
    bool join = true,
  }) {
    final defaults = _settings.options;
    final chosen =
        options ??
        TransferOptions(
          conflict: conflict ?? defaults.conflict,
          preserveTimestamps: preserveTimestamps ?? defaults.preserveTimestamps,
          preservePermissions: defaults.preservePermissions,
          verifyChecksum: defaults.verifyChecksum,
        );
    for (final t in _byPlace[(localPath, remotePath)] ?? const <TransferTask>{}) {
      // Only an active one: with one that is stopped, the user means to
      // start anew.
      if (join &&
          t.isActive &&
          t.direction == direction &&
          t.isDirectory == isDirectory &&
          _sameServer(t, connection)) {
        return t;
      }
    }
    final task =
        TransferTask(
            id: _uuid.v4(),
            direction: direction,
            localPath: localPath,
            remotePath: remotePath,
            isDirectory: isDirectory,
            connection: connection,
            options: chosen,
          )
          ..priority = priority
          ..position = _nextPosition()
          ..filesLoaded = true;
    task.canReconnect = connections != null && task.server.isSaved;
    _tasks.insert(0, task);
    _index(task);
    _hold(task, connection);
    _store.add(task);
    _notifySoon();
    // Those that wait already had their chance.
    if (_hasRoom(direction)) _pump();
    return task;
  }

  /// Copies one file and waits until that is over, for features that need a
  /// file somewhere (folder sync, editing a remote file). It shows in the
  /// list like any other transfer, and the user can pause or cancel it there.
  ///
  /// [conflict] decides about a file at [target], and nothing is asked:
  /// `overwrite` replaces the one that is there when the transfer begins
  /// (one that appears while it runs makes the transfer wait for the user),
  /// `newer` replaces only an older one, `skip` leaves it
  /// ([TransferOutcome.wasSkipped]), `rename` uses a numbered name
  /// ([TransferOutcome.destination]). `ask`
  /// makes the transfer wait for the user.
  ///
  /// The destination is replaced in one step at the end; until then it is as
  /// it was. A dropped connection does not end the wait: the transfer goes
  /// on by itself or when the user resumes it, however long that takes. Use
  /// [TransferTask.done] of the task given to [onStarted], [cancel] or
  /// [pause] to be in control.
  Future<TransferOutcome> transferFile({
    required TransferDirection direction,
    required String source,
    required String target,
    required SshConnection connection,
    TransferConflictPolicy conflict = TransferConflictPolicy.overwrite,
    bool? preserveTimestamps,
    TransferPriority priority = TransferPriority.normal,
    void Function(TransferTask task)? onStarted,
  }) async {
    final up = direction == TransferDirection.upload;
    final task = enqueue(
      direction: direction,
      localPath: up ? source : target,
      remotePath: up ? target : source,
      isDirectory: false,
      connection: connection,
      preserveTimestamps: preserveTimestamps,
      conflict: conflict,
      priority: priority,
      // The source may have changed since the other one read it.
      join: false,
    );
    onStarted?.call(task);
    await task.done;
    return TransferOutcome(task: task, status: task.status, failure: task.failure);
  }

  int _nextPosition() => ++_lastPosition;

  static (String, String) _placeOf(TransferTask task) => (task.localPath, task.remotePath);

  void _index(TransferTask task) => (_byPlace[_placeOf(task)] ??= Set.identity()).add(task);

  static bool _sameServer(TransferTask task, SshConnection connection) =>
      identical(task.connection, connection) || task.server.isSameServer(TransferTask.serverOf(connection));

  void _hold(TransferTask task, SshConnection connection) {
    if (identical(_holding[task], connection)) return;
    _release(task);
    task.connection = connection;
    _holding[task] = connection;
    connection.retain();
  }

  void _release(TransferTask task) {
    final held = _holding.remove(task);
    if (held != null) unawaited(held.release());
  }

  // ------------------------------------------------------------ running

  /// Whether the limits let one more transfer run.
  bool _hasRoom(TransferDirection direction) =>
      _runs.length < _settings.maxConcurrent &&
      _runs.keys.where((t) => t.direction == direction).length < _settings.limitFor(direction);

  void _pump() {
    if (_closing || _disposed || !TransferDirection.values.any(_hasRoom)) return;
    for (final next in waiting) {
      if (_runs.length >= _settings.maxConcurrent) return;
      if (_runs.containsKey(next) || !_hasRoom(next.direction)) continue;
      // Two transfers never write to one place at the same time.
      if (_runs.keys.any((t) => _overlap(t, next))) continue;
      final connection = next.openConnection ?? connections?.live(next.server);
      if (connection == null) {
        _lost(next, _lossOf(next.connection));
        continue;
      }
      _hold(next, connection);
      final over = Completer<void>();
      _runs[next] = (null, over);
      unawaited(
        _run(next, connection).whenComplete(() {
          _runs.remove(next);
          over.complete();
          _pump();
        }),
      );
    }
  }

  static bool _overlap(TransferTask a, TransferTask b) {
    if (a.direction != b.direction) return false;
    final up = a.direction == TransferDirection.upload;
    if (up && !(identical(a.connection, b.connection) || a.server.isSameServer(b.server))) return false;
    final ctx = up ? posix : p.context;
    // Whatever the case, as many file systems do not tell it apart.
    final one = ctx.normalize(up ? a.remotePath : a.localPath).toLowerCase();
    final other = ctx.normalize(up ? b.remotePath : b.localPath).toLowerCase();
    return one == other || ctx.isWithin(one, other) || ctx.isWithin(other, one);
  }

  Future<void> _run(TransferTask task, SshConnection connection) async {
    task
      ..status = TransferStatus.running
      ..failure = null
      ..retryAt = null
      // Files copied before a stop count for the whole as well.
      ..verification = task.planned ? task.verification : TransferVerification.none
      ..phase = TransferPhase.none
      ..finishedAt = null
      ..startedAt ??= DateTime.now();
    _store.touch(task);
    notifyListeners();
    final run = TransferRun(connection, stallLimit: stallLimit, pingLimit: pingLimit);
    _runs[task] = (run, _runs[task]!.$2);
    SftpClient? sftp;
    try {
      await loadFiles(task);
      run.sftp = await run.guard(connection.transferSftp());
      sftp = run.sftp;
      // Known only once connected; a stored one is compared, never replaced
      // without the user (see TransferConnections.open).
      if (task.serverAccepted) {
        task
          ..server = task.server.movedTo(TransferTask.serverOf(connection))
          ..serverAccepted = false;
      } else if (task.server.hostKey == null) {
        task.server = task.server.withHostKey(connection.hostKeyFingerprint);
      }
      final job = task.direction == TransferDirection.upload
          ? UploadJob(this, task, run)
          : DownloadJob(this, task, run);
      await job.execute();
      run.check();
      _finish(task, TransferStatus.completed);
    } on TransferStopped {
      // Whoever stopped it has said what it is now.
    } on Object catch (e) {
      if (task.status != TransferStatus.running) return;
      final failure = _failureOf(e, task, connection);
      if (failure.kind == TransferFailureKind.unknown) {
        transferLog.warn('Unexpected transfer error', error: e, context: {'transfer': task.id});
      }
      if (failure.isConnectionLoss || failure.kind == TransferFailureKind.disconnected) {
        if (sftp != null && connection.isConnected) connection.forgetSftp(sftp);
        _lost(task, failure);
      } else if (failure.kind == TransferFailureKind.exists) {
        _stopped(task, TransferStatus.paused, TransferPhase.needsDecision, failure);
        _emit(TransferEventKind.needsAttention, task);
      } else {
        _failed(task, failure);
      }
    } finally {
      run.close();
      task.meter.stop();
      if (!task.isActive) _release(task);
    }
  }

  TransferFailure _failureOf(Object error, TransferTask task, SshConnection connection) {
    var failure = TransferFailure.from(error, direction: task.direction, name: task.currentFile ?? task.name);
    if (failure.kind == TransferFailureKind.timeout) {
      failure = TransferFailure(TransferFailureKind.connectionLost, failure.message, detail: failure.detail);
    }
    final open = connection.isConnected && !connection.closedByUser;
    if (!open && !failure.isConnectionLoss) {
      // Whatever a request said while the connection went away.
      if (failure.kind == TransferFailureKind.unknown || failure.kind == TransferFailureKind.server) {
        return _lossOf(connection, detail: failure.detail);
      }
      return failure;
    }
    return failure.isConnectionLoss && !open ? _lossOf(connection, detail: failure.detail) : failure;
  }

  static TransferFailure _lossOf(SshConnection? connection, {String? detail}) => connection?.closedByUser ?? false
      ? TransferFailure(TransferFailureKind.disconnected, 'You disconnected from the server.')
      : TransferFailure(TransferFailureKind.connectionLost, 'The connection was lost.', detail: detail);

  /// The connection of [task] is gone: it waits for a new one.
  void _lost(TransferTask task, TransferFailure failure) {
    if (_closing || _disposed) return;
    _stopped(task, TransferStatus.interrupted, TransferPhase.connectionLost, failure);
    if (failure.isConnectionLoss && _recovery.begin(task)) _emit(TransferEventKind.connectionLost, task);
  }

  void _stopped(TransferTask task, TransferStatus status, TransferPhase phase, TransferFailure? failure) {
    task
      ..status = status
      ..phase = phase
      ..failure = failure
      ..currentFile = null
      ..retryAt = null
      ..meter.stop();
    if (!_runs.containsKey(task)) _release(task);
    _store.touch(task);
    unawaited(_store.flush());
    notifyListeners();
  }

  void _failed(TransferTask task, TransferFailure failure) {
    task.failure = failure;
    transferLog.warn('Transfer failed', error: failure.message, context: {'transfer': task.id});
    _finish(task, TransferStatus.failed);
    if (failure.kind == TransferFailureKind.noSpace) _emit(TransferEventKind.noSpace, task);
    if (failure.kind == TransferFailureKind.checksumMismatch) _emit(TransferEventKind.integrityFailed, task);
    if (!_settings.keepFailed) unawaited(remove(task));
  }

  void _finish(TransferTask task, TransferStatus status) {
    task
      ..status = status
      ..phase = TransferPhase.none
      ..currentFile = null
      ..retryAt = null
      ..finishedAt = DateTime.now()
      ..meter.stop();
    if (status == TransferStatus.completed) {
      if (task.direction == TransferDirection.upload) {
        _uploadsCompleted++;
      } else {
        _downloadsCompleted++;
      }
      if (task.isDirectory) {
        // A folder can hold a hundred thousand of them.
        task.files = [
          for (final f in task.files)
            if (f.status != TransferFileStatus.done) f,
        ];
        unawaited(_store.clearFiles(task));
        unawaited(_store.addFiles(task, task.files));
      }
    }
    if (!_runs.containsKey(task)) _release(task);
    _store.touch(task);
    unawaited(_store.flush());
    _trimHistory();
    notifyListeners();
    if (status != TransferStatus.cancelled) {
      _emit(status == TransferStatus.completed ? TransferEventKind.completed : TransferEventKind.failed, task);
    }
    unawaited(_record(task));
    task.markDone();
  }

  void _trimHistory() {
    final finished = _tasks.where((t) => t.isFinished).toList();
    var over = finished.length - historyLimit;
    // Failed ones last, as they can still be tried again.
    for (final failed in [false, true]) {
      for (final t in finished.reversed.toList()) {
        if (over <= 0) return;
        if ((t.status == TransferStatus.failed) != failed) continue;
        // Removing it would delete what Retry could go on from.
        if (t.partialBytes > 0 && !t.discardPending) continue;
        finished.remove(t);
        unawaited(remove(t));
        over--;
      }
    }
  }

  Future<void> _record(TransferTask task) async {
    final up = task.direction == TransferDirection.upload;
    final server = task.server.label;
    final note = task.skippedNote == null ? '' : ' (${task.skippedNote})';
    await activity?.record(
      ActivityCategory.transfer,
      up ? 'upload' : 'download',
      outcome: switch (task.status) {
        TransferStatus.completed => ActivityOutcome.success,
        TransferStatus.cancelled => ActivityOutcome.cancelled,
        _ => ActivityOutcome.failure,
      },
      summary: switch (task.status) {
        TransferStatus.completed =>
          up ? 'Uploaded ${task.name} to $server$note' : 'Downloaded ${task.name} from $server$note',
        TransferStatus.cancelled => '${up ? 'Upload' : 'Download'} of ${task.name} cancelled',
        _ => '${up ? 'Upload' : 'Download'} of ${task.name} failed: ${task.error ?? 'unknown error'}',
      },
      connectionId: task.server.connectionId,
      target: task.remotePath,
      duration: task.startedAt == null ? null : task.finishedAt?.difference(task.startedAt!),
      details: {
        'local': task.localPath,
        'bytes': task.transferredBytes,
        if (task.isDirectory) 'files': task.filesDone,
        if (task.skippedCount > 0) 'skipped': task.skippedCount,
      },
    );
  }

  void _emit(TransferEventKind kind, TransferTask task) {
    if (!_events.isClosed) _events.add(TransferEvent(kind, task));
  }

  // ------------------------------------------------------------ control

  Future<void> _stopRun(TransferTask task, TransferStop why) async {
    final running = _runs[task];
    if (running == null) return;
    running.$1?.stop(TransferStopped(why));
    await running.$2.future;
  }

  /// Stops [task] and keeps what has arrived. One that was interrupted keeps
  /// its reason: resuming it may need the same thing from the user.
  Future<void> pause(TransferTask task) async {
    if (task.isFinished || task.status == TransferStatus.paused) return;
    final why = task.status == TransferStatus.interrupted ? task.failure : null;
    _stopped(task, TransferStatus.paused, TransferPhase.none, why);
    _recovery.leave(task);
    await _stopRun(task, TransferStop.pause);
    await _store.flush();
  }

  Future<void> pauseAll() => Future.wait([
    for (final t in _tasks)
      if (!t.isFinished) pause(t),
  ]);

  /// Ends all attempts to connect again, as the user wants no connections:
  /// their transfers wait until they are resumed or their server is
  /// connected.
  void stopReconnecting() {
    for (final t in _tasks.where((t) => t.isRecovering).toList()) {
      _recovery.leave(t);
      _stopped(
        t,
        TransferStatus.interrupted,
        TransferPhase.connectionLost,
        TransferFailure(TransferFailureKind.disconnected, 'You disconnected from the server.'),
      );
    }
  }

  /// Continues a paused or interrupted transfer, as the user asked: signs in
  /// to its server again if need be, with dialogs. One that waits for a
  /// decision needs [resolveConflicts] instead.
  void resume(TransferTask task) {
    if (!task.isStopped || task.phase == TransferPhase.needsDecision) return;
    if (_asksAboutServer(task)) task.serverAccepted = true;
    task.retryCount++;
    _continue(task);
  }

  /// Resumes all that can be. Not those whose server is no longer the one
  /// they began on: each of them has to be looked at.
  void resumeAll() {
    for (final t in _tasks.reversed.toList()) {
      if (!_asksAboutServer(t) && canResume(t)) resume(t);
    }
  }

  /// Whether [task] shows the question whether to go on at a server that is
  /// not the one it began on. A paused one does not: it asks again.
  static bool _asksAboutServer(TransferTask task) =>
      task.phase == TransferPhase.needsAttention &&
      (task.failure?.kind == TransferFailureKind.hostKey || task.failure?.kind == TransferFailureKind.serverChanged);

  /// Whether [resume] would do something: [task] is stopped, and there is a
  /// connection to its server or one can be made.
  bool canResume(TransferTask task) => task.isStopped && task.phase != TransferPhase.needsDecision && _canConnect(task);

  /// Whether [retry] would do something.
  bool canRetry(TransferTask task) =>
      (task.status == TransferStatus.failed || task.status == TransferStatus.cancelled) && _canConnect(task);

  bool _canConnect(TransferTask task) =>
      task.isConnected || task.canReconnect || connections?.live(task.server) != null;

  /// Queues [task] again, over an open connection or a new one.
  void _continue(TransferTask task) {
    final open = task.openConnection ?? connections?.live(task.server);
    if (open != null) return requeue(task, open);
    task
      ..status = TransferStatus.interrupted
      ..finishedAt = null
      ..failure ??= _lossOf(task.connection);
    _recovery.connectNow(task);
    _store.touch(task);
    notifyListeners();
  }

  /// Puts [task] back in the queue to go on over [connection].
  void requeue(TransferTask task, SshConnection connection) {
    _hold(task, connection);
    task
      ..status = TransferStatus.queued
      ..phase = TransferPhase.none
      ..failure = null
      ..retryAt = null
      ..finishedAt = null;
    _store.touch(task);
    notifyListeners();
    _pump();
  }

  /// Decides about the files of [task] whose destination is taken: all of
  /// them, or only [file]. The transfer goes on once none is left.
  void resolveConflicts(TransferTask task, TransferConflictPolicy policy, {TransferFile? file}) =>
      decideConflicts(task, {
        for (final f in file == null ? task.conflicts : [file]) f: policy,
      });

  /// [resolveConflicts] with a choice for each file.
  void decideConflicts(TransferTask task, Map<TransferFile, TransferConflictPolicy> choices) {
    if (task.phase != TransferPhase.needsDecision) return;
    for (final MapEntry(key: f, value: policy) in choices.entries) {
      if (policy != TransferConflictPolicy.ask) task.decisions[f.seq] = policy;
    }
    final open = task.conflicts.toList();
    if (open.any((f) => !task.decisions.containsKey(f.seq))) return notifyListeners();
    task.phase = TransferPhase.none;
    _continue(task);
  }

  /// What is at the destination of [file], to compare it with what comes:
  /// now, or without a connection to the server when it was last seen; null
  /// when that is not known.
  Future<FileVersion?> destinationOf(TransferTask task, TransferFile file) async {
    try {
      if (task.direction == TransferDirection.download) {
        final st = await FileStat.stat(joinTransferPath(localContext, task.localPath, file.path));
        return st.type == FileSystemEntityType.notFound ? null : FileVersion(size: st.size, modified: st.modified);
      }
      final connection = task.openConnection ?? connections?.live(task.server);
      if (connection == null) return task.taken[file.seq];
      final sftp = await connection.transferSftp().timeout(const Duration(seconds: 10));
      final st = await sftp
          .stat(joinTransferPath(posix, task.remotePath, file.path))
          .timeout(const Duration(seconds: 10));
      final modified = st.modifyTime;
      return FileVersion(
        size: st.size,
        modified: modified == null ? null : DateTime.fromMillisecondsSinceEpoch(modified * 1000),
      );
    } on Object {
      return task.taken[file.seq];
    }
  }

  /// Ends [task] and removes its partial files, or with [keepPartial] leaves
  /// them, so that [retry] can go on from there. Files already copied stay,
  /// and what was at the destination is as it was.
  Future<void> cancel(TransferTask task, {bool keepPartial = false}) async {
    if (task.isFinished) return;
    // Its partial files are removed over the same connection.
    final connection = task.openConnection?..retain();
    task.failure = null;
    _finish(task, TransferStatus.cancelled);
    _recovery.leave(task);
    final over = _ending[task] = _stopRun(task, TransferStop.cancel).then((_) => keepPartial ? null : _discard(task));
    await over;
    if (identical(_ending[task], over)) unawaited(_ending.remove(task));
    unawaited(connection?.release());
    await _store.flush();
  }

  /// Deletes the partial files of a task that is not running. On a server
  /// that is not connected, that waits until it is.
  Future<void> _discard(TransferTask task) async {
    try {
      await loadFiles(task);
      final files = task.files.where((f) => f.mayHavePartial).toList();
      if (files.isEmpty) {
        task.discardPending = false;
        return;
      }
      if (task.direction == TransferDirection.download) {
        await DownloadJob.discard(task, files, localContext);
      } else {
        final connection = task.openConnection ?? connections?.live(task.server);
        if (connection == null) {
          task.discardPending = true;
          _store.touch(task);
          return;
        }
        connection.retain();
        try {
          final sftp = await connection.transferSftp().timeout(const Duration(seconds: 10));
          await UploadJob.discard(sftp, task, files).timeout(const Duration(seconds: 30));
        } finally {
          unawaited(connection.release());
        }
      }
      if (!task.isFinished) return;
      for (final f in files) {
        task.transferredBytes -= f.transferred;
        f
          ..status = TransferFileStatus.pending
          ..transferred = 0
          ..synced = 0;
        _store.touch(task, f);
      }
      task.discardPending = false;
      _store.touch(task);
    } on Object catch (e) {
      task.discardPending = task.direction == TransferDirection.upload;
      _store.touch(task);
      transferLog.warn('Could not remove partial files', error: e, context: {'transfer': task.id});
    }
    if (!_disposed) notifyListeners();
  }

  /// Tries [task] again: files that were copied are not copied again, and
  /// one that was partly copied goes on from there unless that makes no
  /// sense (its source has changed).
  TransferTask? retry(TransferTask task) {
    if (!canRetry(task)) return null;
    unawaited(_retry(task, restart: false));
    return task;
  }

  /// Copies [task] again from the beginning, all of it.
  Future<void> restart(TransferTask task) => _retry(task, restart: true);

  Future<void> _retry(TransferTask task, {required bool restart}) async {
    final fresh = restart || (task.failure?.needsRestart ?? false);
    if (task.isActive && !restart) return;
    final wasFinished = task.isFinished;
    final wasCompleted = task.status == TransferStatus.completed && task.skippedCount == 0;
    final connection = task.openConnection?..retain();
    // Shown as waiting from here on, so that it cannot be started twice.
    _stopped(task, TransferStatus.paused, TransferPhase.none, null);
    _recovery.leave(task);
    await _stopRun(task, TransferStop.pause);
    // Or a partial file still being removed would be continued.
    await _ending[task];
    if (fresh) {
      await _discard(task);
    } else {
      await loadFiles(task);
    }
    if (restart) {
      // What is there now is the copy this made.
      if (wasCompleted) task.options = task.options.withoutExpectation();
      final policy = task.options.conflict;
      if (wasCompleted &&
          !task.isDirectory &&
          (policy == TransferConflictPolicy.newer || policy == TransferConflictPolicy.resume)) {
        // What is there now is the copy this made, not older and complete.
        task.options = task.options.copyWith(conflict: TransferConflictPolicy.overwrite);
      }
      await _store.clearFiles(task);
      task
        ..files = []
        ..skipped.clear()
        ..planned = false
        ..totalBytes = 0
        ..transferredBytes = 0
        ..filesTotal = 0
        ..filesDone = 0
        ..note = null;
      task.decisions.clear();
      task.taken.clear();
    } else {
      _resetFailed(task, fresh: fresh);
    }
    if (task.status != TransferStatus.paused || _disposed) return unawaited(connection?.release());
    task
      ..retryCount += 1
      ..discardPending = false;
    if (wasFinished) {
      _tasks
        ..remove(task)
        ..insert(0, task);
      task.position = _nextPosition();
    }
    _continue(task);
    unawaited(connection?.release());
  }

  /// Marks what failed in [task] to be done again.
  void _resetFailed(TransferTask task, {required bool fresh}) {
    final parents = <String>{
      for (final f in task.files)
        if (f.path.contains('/')) f.path.substring(0, f.path.lastIndexOf('/')),
    };
    for (final f in task.files) {
      if (f.isDirectory) {
        if (f.status != TransferFileStatus.failed) continue;
        // One with nothing in it could not be listed; any other, not made.
        f.status = parents.contains(f.path) ? TransferFileStatus.pending : TransferFileStatus.active;
      } else if (f.status == TransferFileStatus.failed ||
          (fresh && (f.status == TransferFileStatus.active || f.status == TransferFileStatus.finishing))) {
        f.status = f.transferred > 0 && !fresh ? TransferFileStatus.active : TransferFileStatus.pending;
      } else {
        continue;
      }
      if (f.status == TransferFileStatus.pending && fresh) {
        task.transferredBytes -= f.transferred;
        f
          ..transferred = 0
          ..synced = 0;
      }
      f.note = null;
      _store.touch(task, f);
    }
  }

  /// Sets which waiting transfers go first.
  void setPriority(TransferTask task, TransferPriority priority) {
    if (task.priority == priority) return;
    task.priority = priority;
    _store.touch(task);
    notifyListeners();
    _pump();
  }

  /// Moves a waiting transfer to [index] of [waiting].
  void move(TransferTask task, int index) {
    final order = waiting;
    if (!order.remove(task)) return;
    final at = index.clamp(0, order.length);
    final positions = [task.position, ...order.map((t) => t.position)]..sort();
    // Among those of another priority it takes theirs.
    if (order.isNotEmpty) {
      final before = at > 0 ? order[at - 1].priority : null;
      final after = at < order.length ? order[at].priority : null;
      final highest = before?.value ?? TransferPriority.high.value;
      final lowest = after?.value ?? TransferPriority.low.value;
      if (task.priority.value > highest || task.priority.value < lowest) task.priority = (before ?? after)!;
    }
    order.insert(at, task);
    for (var i = 0; i < order.length; i++) {
      order[i].position = positions[i];
      _store.touch(order[i]);
    }
    notifyListeners();
  }

  /// Takes a finished transfer off the list. Its partial files, which
  /// nothing could continue any more, go too unless [keepPartial].
  Future<void> remove(TransferTask task, {bool keepPartial = false}) => _remove([task], keepPartial: keepPartial);

  void clearFinished() => unawaited(_remove(_tasks.where((t) => t.isFinished).toList()));
  void clearCompleted() =>
      unawaited(_remove(_tasks.where((t) => t.isFinished && t.status != TransferStatus.failed).toList()));
  void clearFailed() => unawaited(_remove(_tasks.where((t) => t.status == TransferStatus.failed).toList()));

  Future<void> _remove(List<TransferTask> tasks, {bool keepPartial = false}) async {
    final finished = tasks.where((t) => t.isFinished && _tasks.contains(t)).toList();
    if (finished.isEmpty) return;
    final gone = finished.toSet();
    _tasks.removeWhere(gone.contains);
    for (final t in finished) {
      final alike = _byPlace[_placeOf(t)]?..remove(t);
      if (alike?.isEmpty ?? false) _byPlace.remove(_placeOf(t));
    }
    final done = <TransferTask>[], left = <TransferTask>[];
    for (final t in finished) {
      final clean = keepPartial || (t.status == TransferStatus.completed && !t.discardPending);
      (clean ? done : left).add(t);
      // Stored right away: should the app end now, it does not come back.
      t.removed = true;
      if (!clean) _store.touch(t);
    }
    _store.remove(done);
    notifyListeners();
    for (final t in left) {
      await _stopRun(t, TransferStop.cancel);
      await _discard(t);
      t.discardPending ? _toDiscard.add(t) : _store.remove([t]);
    }
  }

  /// Loads the files of a transfer from an earlier run of the app, for
  /// showing what it holds. Running it does so too.
  Future<void> loadFiles(TransferTask task) async {
    if (task.filesLoaded) return;
    var files = await _store.loadFiles(task);
    if (task.filesLoaded) return;
    if (files.any((f) => !_isPlausible(task, f))) {
      // Not written by this app, which checks names before it stores them.
      transferLog.warn('Ignored the stored files of a transfer', context: {'transfer': task.id});
      files = [];
    }
    task
      ..files = files
      ..filesLoaded = true;
    final up = task.direction == TransferDirection.upload;
    for (final f in files) {
      if (f.status != TransferFileStatus.skipped) continue;
      final path = joinTransferPath(up ? p.context : posix, up ? task.localPath : task.remotePath, f.path);
      task.skipped.add((path: path, reason: f.note ?? ''));
    }
    // A plan that was cut short, or is not there, is made again.
    if (files.isEmpty) task.planned = false;
  }

  /// Whether [f] stays inside the folder of [task]. The database may have
  /// been changed by something else, and files are deleted by these names.
  bool _isPlausible(TransferTask task, TransferFile f) {
    if (f.size < 0 || f.transferred < 0 || f.synced < 0 || (f.appendFrom ?? 0) < 0) return false;
    final names = [if (f.path.isNotEmpty) ...f.path.split('/'), ?f.targetName];
    if (task.direction == TransferDirection.download) {
      return names.every((n) => PathGuard.entryNameError(n, context: localContext) == null);
    }
    return names.every((n) => n.isNotEmpty && n != '.' && n != '..' && !n.contains('/') && !n.contains('\u0000')) &&
        p.isWithin(p.join(p.current, 'x'), p.joinAll([p.current, 'x', ...names, 'y']));
  }

  // ------------------------------------------------------- app lifecycle

  /// Loads the transfers of the last session. Those that were waiting or
  /// running then are interrupted now; see [continueLastSession].
  Future<void> restore() async {
    final List<TransferTask> stored;
    _isLoading = true;
    try {
      stored = await _store.load();
    } on Object catch (e) {
      transferLog.warn('Could not load transfers', error: e);
      _loadFailed = true;
      return;
    } finally {
      _isLoading = false;
      if (!_disposed) notifyListeners();
    }
    if (_disposed) return;
    for (final t in stored) {
      t.canReconnect = connections != null && t.server.isSaved;
      if (t.removed) {
        _toDiscard.add(t);
        continue;
      }
      if (t.isActive || (t.status == TransferStatus.interrupted && t.failure?.needsAttention != true)) {
        t
          ..status = TransferStatus.interrupted
          ..failure = TransferFailure(TransferFailureKind.appClosed, 'The app was closed.');
        _store.touch(t);
      } else if (t.status == TransferStatus.paused && t.failure?.kind == TransferFailureKind.exists) {
        t.phase = TransferPhase.needsDecision;
        try {
          await loadFiles(t);
        } on Object catch (e) {
          transferLog.warn('Could not load the files of a transfer', error: e, context: {'transfer': t.id});
        }
      } else if (t.status == TransferStatus.interrupted) {
        t.phase = TransferPhase.needsAttention;
      }
    }
    final known = _tasks.map((t) => t.id).toSet();
    // Newest first, and behind anything added meanwhile.
    final back = stored.reversed.where((t) => !t.removed && !known.contains(t.id)).toList();
    _tasks.addAll(back);
    back.forEach(_index);
    _lastPosition = _tasks.fold(_lastPosition, (n, t) => max(n, t.position));
    notifyListeners();
    _onConnectionsChanged();
  }

  /// Continues what the end of the last session interrupted, signing in with
  /// the saved logins and without asking anything.
  void continueLastSession() {
    for (final t in _tasks.reversed.toList()) {
      if (t.status != TransferStatus.interrupted || t.failure?.kind != TransferFailureKind.appClosed) continue;
      final open = connections?.live(t.server);
      if (open != null) {
        requeue(t, open);
      } else {
        _recovery.connectNow(t, attended: false);
      }
    }
  }

  /// Stores everything that has changed.
  Future<void> flush() => _store.flush();

  /// The app is closing: stops every transfer where it is, to be continued
  /// in the next session.
  Future<void> shutdown() async {
    if (_closing) return;
    _closing = true;
    _recovery.stopAll();
    final running = _runs.keys.toList();
    for (final t in _tasks.where((t) => t.isActive || t.isRecovering).toList()) {
      t
        ..status = TransferStatus.interrupted
        ..phase = TransferPhase.none
        ..failure = TransferFailure(TransferFailureKind.appClosed, 'The app was closed.')
        ..meter.stop();
      _store.touch(t);
    }
    await Future.wait(running.map((t) => _stopRun(t, TransferStop.shutdown)));
    await _store.flush();
  }

  /// A connection was opened or ended: transfers that wait for one go on,
  /// and partial files that could not be deleted are.
  void _onConnectionsChanged() {
    final source = connections;
    if (source == null || _closing || _disposed) return;
    for (final t in _tasks.reversed.toList()) {
      if (t.status != TransferStatus.interrupted || !_settings.autoResume) continue;
      if (t.failure?.kind == TransferFailureKind.appClosed || _recovery.isConnecting(t)) continue;
      final open = source.live(t.server);
      if (open == null || (identical(open, t.connection) && t.isRecovering)) continue;
      _recovery.leave(t);
      requeue(t, open);
    }
    for (final t in [..._toDiscard, ..._tasks.where((t) => t.discardPending && t.isFinished)]) {
      if (source.live(t.server) == null) continue;
      _toDiscard.remove(t);
      if (_ending.containsKey(t)) continue;
      // Retry waits for this: it would continue a file that is being removed.
      final over = _ending[t] = _discard(t);
      unawaited(
        over.whenComplete(() {
          if (identical(_ending[t], over)) unawaited(_ending.remove(t));
          if (!t.removed) return;
          t.discardPending ? _toDiscard.add(t) : _store.remove([t]);
        }),
      );
    }
  }

  // --------------------------------------------------------------- host

  @override
  Future<bool> localExists(String path) async =>
      await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.notFound;

  @override
  Future<void> restrict(List<String> paths) async {
    for (final path in paths) {
      LocalFileAttributes.chmod(path, 0x1C0);
    }
  }

  @override
  Future<int?> localFreeSpace(String dir) => _freeSpace(dir);

  @override
  Future<bool> mayRunCommands(TransferTask task) async => await connections?.mayRunCommands(task.server) ?? true;

  @override
  void changed(TransferTask task, [TransferFile? file]) {
    _store.touch(task, file);
    _progress();
  }

  @override
  Future<void> saveNow(TransferTask task, TransferFile file) {
    _store.touch(task, file);
    return _store.flush();
  }

  @override
  Future<void> clearFiles(TransferTask task) {
    task
      ..files = []
      ..skipped.clear();
    return _store.clearFiles(task);
  }

  @override
  Future<void> addFiles(TransferTask task, List<TransferFile> files) {
    task.files.addAll(files);
    _progress();
    return _store.addFiles(task, files);
  }

  @override
  void setPhase(TransferTask task, TransferPhase phase) {
    if (task.status != TransferStatus.running || task.phase == phase) return;
    task.phase = phase;
    phase == TransferPhase.transferring ? task.meter.start() : task.meter.stop();
    _progress();
  }

  @override
  void moved(TransferTask task, TransferFile file, int bytes) {
    task.meter.add(bytes);
    // Bytes arrive again: the next drop starts with a short wait.
    _recovery.succeeded(task);
    changed(task, file);
  }

  @override
  void continued(TransferTask task) {
    setPhase(task, TransferPhase.resuming);
    if (task.resumed && task.isDirectory) return;
    task.resumed = true;
    _emit(TransferEventKind.resumed, task);
  }

  /// For [TransferRecovery]: shows and stores a change of [task].
  void recoveryChanged(TransferTask task) {
    _store.touch(task);
    if (!_disposed) notifyListeners();
  }

  void recoveryEvent(TransferEventKind kind, TransferTask task) => _emit(kind, task);

  void _progress() {
    if (_disposed) return;
    // Throttle UI updates to ~10 per second during heavy transfers.
    _notifyTimer ??= Timer(const Duration(milliseconds: 100), () {
      _notifyTimer = null;
      notifyListeners();
    });
  }

  /// Tells of all that is added in one go once.
  void _notifySoon() {
    if (_notifying) return;
    _notifying = true;
    scheduleMicrotask(() {
      _notifying = false;
      notifyListeners();
    });
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _notifyTimer?.cancel();
    _recovery.stopAll();
    _store.close();
    unawaited(_connectionChanges?.cancel());
    for (final (run, _) in _runs.values) {
      run?.stop(const TransferStopped(TransferStop.shutdown));
    }
    unawaited(_events.close());
    super.dispose();
  }
}
