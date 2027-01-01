import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/errors/app_exception.dart';
import '../../core/utilities/batches.dart';
import '../../core/utilities/format.dart';
import '../../domain/entities/activity_event.dart';
import 'file_source.dart';
import 'folder_walk.dart';

/// What is done to a selection of files.
enum FileOperationKind {
  delete('delete', 'delete', 'Deleting', 'Deleted'),
  move('move', 'move', 'Moving', 'Moved'),
  permissions('chmod', 'change', 'Changing permissions of', 'Changed permissions of'),
  owner('chown', 'change', 'Changing the owner of', 'Changed the owner of');

  const FileOperationKind(this.action, this.noun, this.doing, this.done);

  /// Its name in the activity history.
  final String action;

  /// "Wait for the current delete…"
  final String noun;
  final String doing;
  final String done;
}

/// One thing that could not be done, and why.
typedef FileFailure = ({String path, String message});

/// An operation on several items: how far it has got, or how it ended.
class FileOperation {
  const FileOperation({
    required this.kind,
    required this.source,
    required this.total,
    required this.done,
    required this.name,
    required this.contents,
    required this.failures,
    required this.failed,
    required this.skippedLinks,
    required this.stopping,
    required this.running,
  });

  final FileOperationKind kind;
  final FileSource source;

  /// The items the user chose, and how many of them are finished.
  final int total;
  final int done;

  /// The item being worked on.
  final String name;

  /// Files and folders handled inside the chosen folders.
  final int contents;

  /// What went wrong, the first [FileOperations.maxFailures] of [failed].
  final List<FileFailure> failures;
  final int failed;

  /// Links left alone because changing one changes what it points to.
  final int skippedLinks;

  /// The user asked it to stop; it does so after the step under way.
  final bool stopping;
  final bool running;

  bool get stopped => !running && stopping;
}

/// What an operation's steps use to report and to ask whether to go on.
class OperationRun {
  OperationRun._(this._changed);
  final void Function({bool now}) _changed;
  final _cancel = SizeCancellation();
  final _failures = <FileFailure>[];
  int _failed = 0;
  int _contents = 0;
  int _skippedLinks = 0;
  bool _lost = false;

  /// Whether to stop before the next step: the user asked, or the
  /// connection is gone and every further step would fail the same way.
  bool get isOver => _cancel.isCancelled || _lost;

  /// Something inside a chosen folder is done.
  void inside() {
    _contents++;
    _changed(now: false);
  }

  void skipLink() => _skippedLinks++;

  void fail(String path, Object error) {
    final e = AppException.from(error);
    final cause = e.cause;
    if (e.kind == FailureKind.disconnected || cause is SftpAbortError || cause is SSHStateError) {
      // Reported once, not for each step that was under way.
      if (_lost) return;
      _lost = true;
    }
    _failed++;
    if (_failures.length < FileOperations.maxFailures) _failures.add((path: path, message: e.message));
    _changed(now: false);
  }
}

/// Deletes, moves and changes files, outside any page: leaving the file
/// browser does not stop it, and its result waits until the pane is shown
/// again. One operation at a time on each source, by [FileSource.cacheId]:
/// a page opened again shows the same folder through a new source object.
class FileOperations extends Notifier<Map<String, FileOperation>> {
  static const maxFailures = 200;
  static const _progressEvery = Duration(milliseconds: 100);

  final _runs = <String, (OperationRun, Future<void>)>{};

  @override
  Map<String, FileOperation> build() {
    ref.onDispose(() {
      for (final (run, _) in _runs.values) {
        run._cancel.cancel();
      }
    });
    return const {};
  }

  bool isBusy(FileSource source) => _runs.containsKey(source.cacheId);

  /// Stops the operation on [source] before its next step.
  void stop(FileSource source) {
    final run = _runs[source.cacheId]?.$1;
    if (run == null) return;
    run._cancel.cancel();
    run._changed();
  }

  /// Completes when nothing runs on [source].
  Future<void> idle(FileSource source) => _runs[source.cacheId]?.$2 ?? Future.value();

  /// Forgets a finished operation's result.
  void dismiss(FileSource source) {
    if (isBusy(source) || !state.containsKey(source.cacheId)) return;
    state = {...state}..remove(source.cacheId);
  }

  /// Runs [step] on each of [entries] in turn and returns how it went, or
  /// null when another operation is still running on [source]. A step that
  /// fails is noted and the next one is tried; a step returns whether it
  /// did all it had to. [where] names the server for the activity history.
  Future<FileOperation?> run(
    FileOperationKind kind,
    FileSource source,
    List<FileEntry> entries,
    Future<bool> Function(FileEntry entry, OperationRun run) step, {
    String? where,
  }) async {
    if (isBusy(source) || entries.isEmpty) return null;
    var done = 0;
    var name = entries.first.name;
    var running = true;
    late final OperationRun run;
    final sinceShown = Stopwatch()..start();

    FileOperation snapshot() => FileOperation(
      kind: kind,
      source: source,
      total: entries.length,
      done: done,
      name: name,
      contents: run._contents,
      failures: List.unmodifiable(run._failures),
      failed: run._failed,
      skippedLinks: run._skippedLinks,
      stopping: run._cancel.isCancelled,
      running: running,
    );

    void changed({bool now = true}) {
      if (!now && sinceShown.elapsed < _progressEvery) return;
      sinceShown.reset();
      if (ref.mounted) state = {...state, source.cacheId: snapshot()};
    }

    run = OperationRun._(changed);
    final finished = Completer<void>();
    _runs[source.cacheId] = (run, finished.future);
    try {
      for (final e in entries) {
        if (run.isOver) break;
        name = e.name;
        changed();
        try {
          if (await step(e, run)) done++;
        } on Object catch (err) {
          run.fail(e.path, err);
        }
      }
    } finally {
      running = false;
      _runs.remove(source.cacheId);
      changed();
      finished.complete();
    }
    final result = snapshot();
    if (source.isRemote && ref.mounted) unawaited(_record(result, where));
    return result;
  }

  /// Counts and the server only: which files is the user's business.
  Future<void> _record(FileOperation op, String? where) => ref
      .read(activityRecorderProvider)
      .record(
        ActivityCategory.transfer,
        op.kind.action,
        outcome: op.failed > 0
            ? ActivityOutcome.failure
            : op.stopped && op.done < op.total
            ? ActivityOutcome.cancelled
            : ActivityOutcome.success,
        summary:
            '${op.kind.done} ${op.done == op.total ? '' : '${op.done} of '}${plural(op.total, 'item')}'
            '${where == null ? '' : ' on $where'}${op.failed > 0 ? ': ${op.failed} could not be changed' : ''}',
      );
}

final fileOperationsProvider = NotifierProvider<FileOperations, Map<String, FileOperation>>(FileOperations.new);

/// How many files of one folder are changed at a time.
const _parallel = 16;

/// Deletes [entry]; a folder with everything inside it, one listing and one
/// item at a time, so it can be stopped and says what could not be deleted.
/// Links are removed, never followed. Returns whether all of it is gone.
Future<bool> deleteTree(FileSource source, FileEntry entry, OperationRun run) async {
  if (!entry.isDirectory || entry.isSymlink) {
    await source.delete(entry);
    return true;
  }
  // The listing the user chose from may be old: a link put in the folder's
  // place since must not lead the delete elsewhere.
  final now = await source.stat(entry.path, followLinks: false);
  if (now.isSymlink) {
    await source.delete(now);
    return true;
  }
  return _deleteFolder(source, entry.path, run);
}

Future<bool> _deleteFolder(FileSource source, String path, OperationRun run) async {
  final walker = source.sizeWalker;
  final entries = [
    for (final e in await _list(walker, path))
      if (!await _hasNoUsableName(source, walker.join(path, e.name))) e,
  ];
  var all = true;
  final files = [
    for (final e in entries)
      if (e.kind != SizeWalkKind.directory) e,
  ];
  await inBatches(files, (e) async {
    if (run.isOver) {
      all = false;
      return;
    }
    final file = walker.join(path, e.name);
    try {
      await source.delete(
        FileEntry(name: e.name, path: file, isDirectory: false, isSymlink: e.kind == SizeWalkKind.symlink),
      );
      run.inside();
    } on Object catch (err) {
      all = false;
      run.fail(file, err);
    }
  }, size: _parallel);
  for (final e in entries.where((e) => e.kind == SizeWalkKind.directory)) {
    if (run.isOver) return false;
    final folder = walker.join(path, e.name);
    try {
      if (await _deleteFolder(source, folder, run)) {
        run.inside();
      } else {
        all = false;
      }
    } on Object catch (err) {
      all = false;
      run.fail(folder, err);
    }
  }
  // Only once nothing else is left: deleting it now would take what was
  // left on purpose or by a refusal.
  if (!all || run.isOver) return false;
  await source.delete(FileEntry(name: path, path: path, isDirectory: true));
  return true;
}

/// Whether [path] was listed here under a name that does not lead back to
/// it: one not in UTF-8, common in old archives. It goes with its folder,
/// which the system deletes without spelling the names out.
Future<bool> _hasNoUsableName(FileSource source, String path) async =>
    !source.isRemote && path.contains('\uFFFD') && !await source.exists(path);

/// Sets permissions: [folders] on folders and [files] on files, and with
/// [recursive] on everything inside the folders too. A link inside a folder
/// is never followed or changed; nor are devices, pipes and sockets.
Future<bool> changePermissions(
  FileSource source,
  FileEntry entry,
  OperationRun run, {
  required int files,
  required int folders,
  required bool recursive,
}) => _changeTree(
  source,
  entry,
  run,
  recursive: recursive,
  // A folder that is about to open up must do so before it is read, and one
  // that is about to close must be read first.
  folderFirst: folders & 0x140 == 0x140,
  change: (path, folder, _, _) => source.chmod(path, folder ? folders : files),
);

/// Gives files to [uid] and [gid]; null keeps each item's own.
Future<bool> changeOwner(
  FileSource source,
  FileEntry entry,
  OperationRun run, {
  required int? uid,
  required int? gid,
  required bool recursive,
}) => _changeTree(
  source,
  entry,
  run,
  recursive: recursive,
  folderFirst: false,
  change: (path, _, ownUid, ownGid) async {
    var u = uid ?? ownUid;
    var g = gid ?? ownGid;
    if (u == null || g == null) {
      final now = await source.stat(path);
      u ??= now.uid;
      g ??= now.gid;
    }
    // Sent as a pair: with one of them missing nothing would change, and a
    // made-up one would be applied.
    if (u == null || g == null) {
      throw AppException(FailureKind.unsupported, 'The server does not say who owns it, so give both numbers.');
    }
    await source.chown(path, u, g);
  },
);

/// Changes one item; [uid] and [gid] are its own, where they are known.
typedef _Change = Future<void> Function(String path, bool folder, int? uid, int? gid);

Future<bool> _changeTree(
  FileSource source,
  FileEntry entry,
  OperationRun run, {
  required bool recursive,
  required bool folderFirst,
  required _Change change,
}) async {
  if (entry.isSymlink) {
    // Only when it is all the user chose, and then on purpose: its target.
    final target = await source.stat(entry.path);
    await change(entry.path, target.isDirectory, target.uid, target.gid);
    return true;
  }
  if (!recursive || !entry.isDirectory) {
    // The owner is asked for again: the one listed may be out of date, and
    // half of it is sent back.
    await change(entry.path, entry.isDirectory, null, null);
    return true;
  }
  final now = await source.stat(entry.path, followLinks: false);
  if (now.isSymlink) {
    run.skipLink();
    return true;
  }
  return _changeFolder(source, entry.path, run, folderFirst: folderFirst, change: change, uid: now.uid, gid: now.gid);
}

Future<bool> _changeFolder(
  FileSource source,
  String path,
  OperationRun run, {
  required bool folderFirst,
  required _Change change,
  int? uid,
  int? gid,
}) async {
  if (folderFirst) await change(path, true, uid, gid);
  final walker = source.sizeWalker;
  final entries = await _list(walker, path);
  var all = true;
  await inBatches(
    [
      for (final e in entries)
        if (e.kind != SizeWalkKind.directory) e,
    ],
    (e) async {
      if (run.isOver) {
        all = false;
        return;
      }
      if (e.kind == SizeWalkKind.symlink) return run.skipLink();
      if (e.kind != SizeWalkKind.file) return;
      final file = walker.join(path, e.name);
      try {
        await change(file, false, e.uid, e.gid);
        run.inside();
      } on Object catch (err) {
        all = false;
        run.fail(file, err);
      }
    },
    size: _parallel,
  );
  for (final e in entries.where((e) => e.kind == SizeWalkKind.directory)) {
    if (run.isOver) return false;
    final folder = walker.join(path, e.name);
    try {
      final ok = await _changeFolder(
        source,
        folder,
        run,
        folderFirst: folderFirst,
        change: change,
        uid: e.uid,
        gid: e.gid,
      );
      ok ? run.inside() : all = false;
    } on Object catch (err) {
      all = false;
      run.fail(folder, err);
    }
  }
  if (run.isOver) return false;
  if (!folderFirst) await change(path, true, uid, gid);
  return all;
}

Future<List<SizeWalkEntry>> _list(SizeWalkSource walker, String path) async {
  try {
    return await walker.listForSize(path);
  } on Object catch (e) {
    throw AppException.from(e, action: 'Listing $path');
  }
}
