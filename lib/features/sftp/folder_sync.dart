import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/errors/app_exception.dart';
import '../../core/platform/local_files.dart';
import '../../core/security/private_files.dart';
import '../../core/utilities/batches.dart';
import '../../core/utilities/format.dart';
import '../../domain/entities/activity_event.dart';
import '../../domain/entities/sftp_profile.dart' show TransferConflictPolicy;
import '../ssh/ssh_connection.dart';
import 'file_operations.dart' show FileFailure;
import 'file_source.dart';
import 'folder_compare.dart';
import 'sync_plan.dart';
import 'transfer_job.dart';
import 'transfer_partial.dart';
import 'transfer_queue.dart';

/// How far a synchronisation has got, or how it ended.
class SyncProgress {
  const SyncProgress({
    required this.localRoot,
    required this.remoteRoot,
    required this.total,
    required this.done,
    required this.copied,
    required this.deleted,
    required this.failures,
    required this.failed,
    required this.stopping,
    required this.running,
    required this.deleting,
    this.current,
    this.notDeleted,
  });

  final String localRoot;
  final String remoteRoot;

  /// Steps chosen, and those that are over, well or not. The rest was not
  /// begun, or was under way when it was stopped or the connection was lost.
  final int total;
  final int done;
  final int copied;
  final int deleted;

  /// The first [FolderSyncs.maxFailures] of [failed], by relative path.
  final List<FileFailure> failures;
  final int failed;
  final bool stopping;
  final bool running;
  final bool deleting;
  final String? current;

  /// Why nothing was deleted although that was chosen.
  final String? notDeleted;

  bool get stopped => !running && stopping;
}

/// Carries out plans the user has agreed to, outside any page: leaving the
/// file browser does not stop it. One at a time.
///
/// Folders are made first, then files are copied through the transfer queue,
/// and only when all of that went well is anything deleted. Each step looks
/// again at what it is about to change: what is no longer as it was when the
/// folders were compared is left alone and reported.
class FolderSyncs extends Notifier<SyncProgress?> {
  static const maxFailures = 200;

  /// Handed to the queue at a time, so that a stop leaves few behind and
  /// other transfers get their turn.
  static const _lanes = 4;

  _Run? _run;

  @override
  SyncProgress? build() {
    ref.onDispose(() => _run?._stopping = true);
    return null;
  }

  bool get isRunning => _run != null;

  /// Starts nothing new. With [cancelTransfers], copies under way are
  /// cancelled too, and what was to be replaced stays as it is.
  void stop({bool cancelTransfers = true}) {
    final run = _run;
    if (run == null) return;
    run.stop();
    if (!cancelTransfers) return;
    final queue = ref.read(transferQueueProvider);
    for (final t in run.tasks.toList()) {
      unawaited(queue.cancel(t));
    }
  }

  /// The user disconnects from [source]: what is being copied goes on, as
  /// other transfers do, and nothing else is begun.
  void leaving(FileSource source) {
    if (identical(_run?.remote, source)) stop(cancelTransfers: false);
  }

  /// Forgets how the last one ended.
  void dismiss() {
    if (!isRunning) state = null;
  }

  /// Does the [selected] steps of [plan]. Deletions are done only when
  /// [confirmedDeletions] is their exact number: what the user agreed to.
  Future<SyncProgress> start({
    required SyncPlan plan,
    required Set<SyncAction> selected,
    required FileSource local,
    required RemoteFileSource remote,
    required SshConnection connection,
    int confirmedDeletions = 0,
    String? where,
  }) async {
    if (isRunning) throw AppException(FailureKind.validation, 'Wait for the current synchronisation, or stop it.');
    final queue = ref.read(transferQueueProvider);
    final run = _run = _Run(
      plan: plan,
      selected: selected,
      local: local,
      remote: remote,
      connection: connection,
      queue: queue,
      confirmedDeletions: confirmedDeletions,
      changed: (progress) {
        if (ref.mounted) state = progress;
      },
    );
    // Kept open until the last step, also when another server is opened.
    connection.retain();
    try {
      await run.execute();
    } finally {
      _run = null;
      unawaited(connection.release());
    }
    final result = run.snapshot(running: false);
    if (ref.mounted) {
      state = result;
      unawaited(_record(result, where));
    }
    return result;
  }

  Future<void> _record(SyncProgress r, String? where) => ref
      .read(activityRecorderProvider)
      .record(
        ActivityCategory.transfer,
        'sync',
        outcome: r.failed > 0
            ? ActivityOutcome.failure
            : r.stopped
            ? ActivityOutcome.cancelled
            : r.notDeleted != null
            ? ActivityOutcome.failure
            : ActivityOutcome.success,
        summary: [
          'Synchronised a folder${where == null ? '' : ' with $where'}: ${plural(r.copied, 'file')} copied',
          if (r.deleted > 0) '${plural(r.deleted, 'item')} deleted',
          if (r.failed > 0) '${r.failed} failed',
          if (r.total > r.done) '${r.total - r.done} not done',
        ].join(', '),
      );
}

final folderSyncProvider = NotifierProvider<FolderSyncs, SyncProgress?>(FolderSyncs.new);

class _Run {
  _Run({
    required this.plan,
    required this.selected,
    required this.local,
    required this.remote,
    required this.connection,
    required this.queue,
    required this.confirmedDeletions,
    required this.changed,
  });

  final SyncPlan plan;
  final Set<SyncAction> selected;
  final FileSource local;
  final RemoteFileSource remote;
  final SshConnection connection;
  final TransferQueue queue;
  final int confirmedDeletions;
  final void Function(SyncProgress progress) changed;

  /// Copies under way.
  final tasks = <TransferTask>{};

  final _failures = <FileFailure>[];
  int _failed = 0;
  int _done = 0;
  int _copied = 0;
  int _deleted = 0;
  bool _stopping = false;
  bool _lost = false;
  bool _deleting = false;
  String? _current;
  String? _notDeleted;
  final _sinceShown = Stopwatch()..start();

  bool get _isOver => _stopping || _lost;

  void stop() {
    _stopping = true;
    changed(snapshot());
  }

  SyncProgress snapshot({bool running = true}) => SyncProgress(
    localRoot: plan.comparison.localRoot,
    remoteRoot: plan.comparison.remoteRoot,
    total: selected.length,
    done: _done,
    copied: _copied,
    deleted: _deleted,
    failures: List.unmodifiable(_failures),
    failed: _failed,
    stopping: _stopping,
    running: running,
    deleting: _deleting,
    current: running ? _current : null,
    notDeleted: _notDeleted,
  );

  void _report({bool now = false}) {
    if (!now && _sinceShown.elapsed < const Duration(milliseconds: 100)) return;
    _sinceShown.reset();
    changed(snapshot());
  }

  void _over() {
    _done++;
    _report();
  }

  /// Notes that the step at [path] went wrong, and is over.
  void _fail(String path, Object error) {
    final e = AppException.from(error);
    final cause = e.cause;
    if (e.kind == FailureKind.disconnected || cause is SftpAbortError || cause is SSHStateError) {
      // Reported once, not for each step that was under way.
      if (_lost) return;
      _lost = true;
    }
    _failed++;
    if (_failures.length < FolderSyncs.maxFailures) _failures.add((path: path, message: e.message));
    _over();
  }

  FileSource _side({required bool server}) => server ? remote : local;
  String _path(String path, {required bool server}) =>
      server ? plan.comparison.remotePath(path) : plan.comparison.localPath(path);

  Future<void> execute() async {
    _report(now: true);
    final copies = [
      for (final a in plan.copies)
        if (selected.contains(a)) a,
    ];
    // Reversed: what is in a folder goes before the folder.
    final deletions = [
      for (final a in plan.deletions.reversed)
        if (selected.contains(a)) a,
    ];
    await _makeFolders([
      for (final a in copies)
        if (a.isDirectory) a,
    ]);
    await _copyAll([
      for (final a in copies)
        if (!a.isDirectory) a,
    ]);
    if (deletions.isEmpty) return;
    _notDeleted = _refusal(deletions.length);
    if (_notDeleted == null) await _deleteAll(deletions);
  }

  String? _refusal(int deletions) {
    if (_stopping) return 'Nothing was deleted, as it was stopped before that.';
    if (_failed > 0) return 'Nothing was deleted, as not everything was copied.';
    if (SyncPlan.mirrorRefusal(plan.comparison, plan.direction) case final reason?) return reason;
    if (deletions != confirmedDeletions) return 'Nothing was deleted, as that was not confirmed.';
    return null;
  }

  /// What is at [path] now, links not followed; null when nothing is.
  static Future<FileEntry?> _at(FileSource source, String path) async {
    try {
      return await source.stat(path, followLinks: false);
    } on AppException catch (e) {
      final cause = e.cause;
      if (e.kind == FailureKind.notFound || (cause is SftpStatusError && cause.code == SftpStatusCode.noSuchFile)) {
        return null;
      }
      rethrow;
    }
  }

  static bool _isFolder(FileEntry? e) => e != null && e.isDirectory && !e.isSymlink;

  static bool _isStill(FileEntry? now, SideEntry then) =>
      now != null &&
      !now.isSymlink &&
      !now.isSpecial &&
      !now.isDirectory &&
      now.size == then.size &&
      (now.modified == null ? null : epochSeconds(now.modified!)) == then.modified;

  /// Refuses to go through a link that has taken the place of a folder on
  /// the way to [path]: it leads out of the folder that was compared.
  Future<void> _checkWay(String path, {required bool server}) async {
    final names = path.split('/');
    final folders = [for (var i = 1; i < names.length; i++) names.sublist(0, i).join('/')];
    // Together, or a deep tree would wait for a round trip at each level.
    final now = await Future.wait([for (final f in folders) _at(_side(server: server), _path(f, server: server))]);
    for (final (i, folder) in folders.indexed) {
      if (!_isFolder(now[i])) {
        throw AppException(
          FailureKind.validation,
          '"${printable(folder)}" is no longer a folder ${_where(server)}, so it was left alone.',
        );
      }
    }
  }

  static String _where(bool server) => server ? 'on the server' : 'on this computer';

  static AppException _changed(SyncAction a, {required bool server}) => AppException(
    FailureKind.validation,
    'It changed ${_where(server)} after the folders were compared, so it was left alone.',
  );

  Future<void> _makeFolders(List<SyncAction> folders) async {
    for (final a in folders) {
      if (_isOver) return;
      _current = a.path;
      try {
        await _checkWay(a.path, server: a.onServer);
        final target = _path(a.path, server: a.onServer);
        final there = await _at(_side(server: a.onServer), target);
        if (there == null) {
          final from = await _at(_side(server: !a.onServer), _path(a.path, server: !a.onServer));
          if (!_isFolder(from)) throw _changed(a, server: !a.onServer);
          await _makeFolder(target, onServer: a.onServer, private: TransferJob.isPrivate(from!.mode));
        } else if (!_isFolder(there)) {
          throw _changed(a, server: a.onServer);
        }
        _over();
      } on Object catch (e) {
        _fail(a.path, e);
      }
    }
  }

  /// A folder only its owner may open stays one, as in any folder transfer.
  Future<void> _makeFolder(String path, {required bool onServer, required bool private}) async {
    final closed = private && PrivateFiles.applies;
    if (onServer) return closed ? remote.fs.mkdirPrivate(path) : remote.fs.mkdir(path);
    await local.mkdir(path);
    if (closed) LocalFileAttributes.chmod(path, 0x1C0);
  }

  Future<void> _copyAll(List<SyncAction> files) async {
    var next = 0;
    Future<void> lane() async {
      while (next < files.length && !_isOver) {
        final a = files[next++];
        _current = a.path;
        _report();
        try {
          await _copy(a);
          _copied++;
          _over();
        } on _Stopped {
          return;
        } on Object catch (e) {
          _fail(a.path, e);
        }
      }
    }

    await Future.wait([for (var i = 0; i < FolderSyncs._lanes; i++) lane()]);
  }

  Future<void> _copy(SyncAction a) async {
    final from = !a.onServer;
    final source = _path(a.path, server: from), target = _path(a.path, server: a.onServer);
    await _checkWay(a.path, server: from);
    await _checkWay(a.path, server: a.onServer);
    if (!_isStill(await _at(_side(server: from), source), a.source!)) throw _changed(a, server: from);
    if (_isOver) throw const _Stopped();
    final options = queue.settings.options;
    final task = queue.enqueue(
      direction: a.onServer ? TransferDirection.upload : TransferDirection.download,
      localPath: a.onServer ? source : target,
      remotePath: a.onServer ? target : source,
      isDirectory: false,
      connection: connection,
      options: TransferOptions(
        conflict: TransferConflictPolicy.overwrite,
        // The queue looks again at what is there, when it begins and when it
        // puts the copy in place: it may be a long time from now.
        destination: a.target?.expectation ?? const TransferExpectation.nothing(),
        // Without the times, the next comparison would find them all again.
        preserveTimestamps: true,
        preservePermissions: options.preservePermissions,
        verifyChecksum: options.verifyChecksum,
      ),
      join: false,
    );
    tasks.add(task);
    try {
      await Future.any([task.done, connection.closed]);
    } finally {
      tasks.remove(task);
    }
    // It waits in the queue for a new connection, perhaps for good, and what
    // is here looks through the old one.
    if (!task.isFinished) {
      throw AppException(
        FailureKind.disconnected,
        'The connection was lost. Copies that were under way stay in the transfer list.',
      );
    }
    if (task.status == TransferStatus.completed && task.skippedCount == 0) return;
    if (_stopping && task.status == TransferStatus.cancelled) throw const _Stopped();
    throw AppException(FailureKind.sftp, switch (task.status) {
      TransferStatus.cancelled => 'The transfer was cancelled.',
      _ => task.error ?? 'It was not copied.',
    });
  }

  Future<void> _deleteAll(List<SyncAction> deletions) async {
    _deleting = true;
    _report(now: true);
    final server = deletions.first.onServer;
    try {
      // With the source folder gone (a drive taken out), everything in it
      // would look missing.
      final root = server ? plan.comparison.localRoot : plan.comparison.remoteRoot;
      if (!(await _side(server: !server).stat(root)).isDirectory) throw const FileSystemException('Not a folder');
    } on Object {
      _notDeleted = 'Nothing was deleted, as the folder ${_where(!server)} can no longer be read.';
      return;
    }
    // Files first, a few at a time; then folders, the innermost first.
    await inBatches(deletions.where((a) => !a.isDirectory).toList(), _delete, size: 8);
    for (final a in deletions) {
      if (a.isDirectory) await _delete(a);
    }
  }

  Future<void> _delete(SyncAction a) async {
    if (_isOver) return;
    _current = a.path;
    try {
      final target = _path(a.path, server: a.onServer);
      if (await _at(_side(server: !a.onServer), _path(a.path, server: !a.onServer)) != null) {
        throw AppException(
          FailureKind.validation,
          'It is ${_where(!a.onServer)} now, so it was not deleted ${_where(a.onServer)}.',
        );
      }
      await _checkWay(a.path, server: a.onServer);
      final now = await _at(_side(server: a.onServer), target);
      if (now != null) {
        if (a.isDirectory) {
          if (!_isFolder(now)) throw _changed(a, server: a.onServer);
          // Never with its contents: what is in it now was not in the plan.
          a.onServer ? await remote.fs.removeEmptyFolder(target) : await Directory(target).delete();
        } else {
          if (!_isStill(now, a.target!)) throw _changed(a, server: a.onServer);
          await _side(server: a.onServer).delete(now);
        }
        _deleted++;
      }
      _over();
    } on Object catch (e) {
      _fail(a.path, e);
    }
  }
}

/// The user stopped it before this step was done.
class _Stopped implements Exception {
  const _Stopped();
}
