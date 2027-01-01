import 'dart:async';
import 'dart:collection';

import 'package:dartssh2/dartssh2.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../../core/logging/app_logger.dart';
import '../../core/utilities/format.dart';
import '../../domain/entities/entities.dart';
import 'remote_fs.dart';
import 'transfer_checksum.dart';
import 'transfer_conflict.dart';
import 'transfer_failure.dart';
import 'transfer_run.dart';
import 'transfer_task.dart';

final transferLog = Logger('sftp.transfers');

/// What the queue does for a running transfer.
abstract interface class TransferHost {
  /// The rules for file names on this computer.
  p.Context get localContext;

  /// Whether file modes mean something on this computer.
  bool get keepPrivateModes;
  int get maxDepth;
  int get maxEntries;

  /// Whether anything is at [path] on this computer, links not followed.
  Future<bool> localExists(String path);

  /// Makes [paths] on this computer readable by the user alone.
  Future<void> restrict(List<String> paths);

  /// Bytes free for the user in the folder [dir] here; null if unknown.
  Future<int?> localFreeSpace(String dir);

  /// Whether the app may run commands on the task's server.
  Future<bool> mayRunCommands(TransferTask task);

  /// Shows a change, and stores it (with [file]) within a second or so.
  void changed(TransferTask task, [TransferFile? file]);

  /// Stores [task] and [file] before anything else happens.
  Future<void> saveNow(TransferTask task, TransferFile file);

  /// Forgets the stored files of [task].
  Future<void> clearFiles(TransferTask task);

  /// Stores files that were just found, and keeps them in [task].
  Future<void> addFiles(TransferTask task, List<TransferFile> files);

  void setPhase(TransferTask task, TransferPhase phase);

  /// [bytes] more have been copied.
  void moved(TransferTask task, TransferFile file, int bytes);

  /// [task] goes on from where it was stopped.
  void continued(TransferTask task);
}

/// Copies one transfer over one connection: lists a folder, makes the
/// folders, copies the files that are left and sees to what remains. Stopped
/// at any point, another job for the same task goes on from there.
///
/// The parts that differ between uploading and downloading are abstract.
abstract class TransferJob {
  TransferJob(this.host, this.task, this.run) : fs = RemoteFs(run.sftp);

  final TransferHost host;
  final TransferTask task;
  final TransferRun run;
  final RemoteFs fs;

  SftpClient get sftp => run.sftp;
  TransferOptions get options => task.options;

  /// Files from this size on have their progress stored before anything is
  /// copied, and are copied one at a time; smaller ones [_lanes] at a time,
  /// as most of their time is spent waiting for answers.
  static const largeFile = 1 << 20;
  static const _lanes = 4;

  // ------------------------------------------------------- per direction

  /// Finds out about a single file, and what is at its destination.
  Future<void> planFile(TransferFile file);

  /// Lists the folder [folder] of the source and adds what is in it.
  Future<void> planFolder(TransferFile folder);

  /// Makes the folder at the destination unless it is there.
  Future<void> makeFolders(List<TransferFile> folders);

  /// Asks again what to do with [file], whose destination is taken, now that
  /// the user has chosen [policy].
  Future<void> decideAgain(TransferFile file, TransferConflictPolicy policy);

  /// Deletes the partial file of [file], if there is one.
  Future<void> discardPartial(TransferFile file);

  /// What is at the destination of [file] now, links not followed; null when
  /// that is neither nothing nor a regular file.
  Future<TransferExpectation?> destinationNow(TransferFile file);

  /// Copies [file], or goes on copying it.
  Future<void> copy(TransferFile file);

  /// Gives a folder this transfer made its time and permissions.
  Future<void> finishFolder(TransferFile folder);

  /// Bytes free at the destination, or null when nobody knows.
  Future<int?> freeSpace();

  /// "on this computer" or "on the server".
  String get destinationPlace;

  // -------------------------------------------------------------- the run

  Future<void> execute() async {
    if (!task.planned) {
      await host.clearFiles(task);
      if (task.isDirectory) {
        host.setPhase(task, TransferPhase.scanning);
        await planFolder(TransferFile(seq: 0, path: '', isDirectory: true));
      } else {
        final file = TransferFile(seq: 0, path: '');
        await checkDestination(file);
        await planFile(file);
        await host.addFiles(task, [file]);
      }
      task.planned = true;
      host.changed(task);
    } else {
      // Folders that could not be listed the last time.
      final again = task.files.where((f) => f.isDirectory && f.status == TransferFileStatus.active).toList();
      if (again.isNotEmpty) host.setPhase(task, TransferPhase.scanning);
      for (final folder in again) {
        await planFolder(folder);
      }
    }
    await _applyDecisions();
    _countEverything();
    await _checkSpace();
    if (task.isDirectory) await _makeFolders();
    await _copyFiles();
    final failed = task.files.where((f) => f.status == TransferFileStatus.failed).length;
    final open = task.conflicts.length;
    if (failed == 0 && open == 0 && task.isDirectory) {
      host.setPhase(task, TransferPhase.finishing);
      // The innermost first: putting something in a folder changes its time.
      for (final folder in task.files.reversed) {
        run.check();
        if (folder.isDirectory && folder.status == TransferFileStatus.done && !folder.replaces) {
          await finishFolder(folder);
        }
      }
    }
    if (open > 0) {
      throw TransferFailure(
        TransferFailureKind.exists,
        open == 1
            ? '"${printable(_shownName(task.conflicts.first))}" is already $destinationPlace.'
            : '$open files are already $destinationPlace.',
      );
    }
    if (failed > 0) {
      final notes = task.failedFiles.take(20).map((f) => '${printable(f.path)}: ${f.note}');
      throw TransferFailure(
        TransferFailureKind.partly,
        '${formatCount(failed)} of ${plural(task.filesTotal, 'file')} could not be copied: '
        '${task.failedFiles.first.note ?? 'unknown error'}',
        detail: [...notes, if (failed > 20) 'and ${failed - 20} more'].join('\n'),
      );
    }
  }

  Future<void> _applyDecisions() async {
    for (final f in task.conflicts.toList()) {
      final policy = task.decisions.remove(f.seq);
      if (policy == null || policy == TransferConflictPolicy.ask) continue;
      final arrived = f.transferred > 0;
      f
        ..status = TransferFileStatus.pending
        ..note = null;
      await decideAgain(f, policy);
      if (f.status == TransferFileStatus.skipped) {
        await discardPartial(f);
      } else if (f.appendFrom != null && arrived) {
        // It goes on from what is there, not from what arrived beside it.
        await discardPartial(f);
        setBytes(f, 0);
      } else if (arrived && f.status == TransferFileStatus.pending) {
        // It was complete and only waited to be put in place.
        f.status = TransferFileStatus.active;
      }
      host.changed(task, f);
    }
  }

  String _shownName(TransferFile f) => f.path.isEmpty ? task.name : p.posix.basename(f.path);

  void _countEverything() {
    var total = 0, moved = 0, files = 0, done = 0;
    for (final f in task.files) {
      if (f.isDirectory || f.status == TransferFileStatus.skipped) continue;
      files++;
      total += f.size;
      moved += f.transferred;
      if (f.status == TransferFileStatus.done) done++;
    }
    task
      ..totalBytes = total
      ..transferredBytes = moved
      ..filesTotal = files
      ..filesDone = done;
    host.changed(task);
  }

  Future<void> _checkSpace() async {
    var needed = 0;
    for (final f in task.files) {
      if (!f.isDirectory && !f.status.isSettled) needed += f.size - f.transferred;
    }
    // Not worth asking for a small file; a full disk is noticed anyway.
    if (needed < largeFile) return;
    final free = await freeSpace();
    if (free == null || free >= needed) return;
    throw TransferFailure(
      TransferFailureKind.noSpace,
      'Not enough space $destinationPlace: ${formatBytes(needed)} needed, ${formatBytes(free)} free.',
    );
  }

  /// Makes the folders that files are still to be put in, and those that
  /// were not made yet.
  Future<void> _makeFolders() async {
    final needed = <String>{};
    for (final f in task.files) {
      if (f.isDirectory || f.status.isSettled) continue;
      for (var dir = _parent(f.path); needed.add(dir) && dir.isNotEmpty; dir = _parent(dir)) {}
    }
    final folders = [
      for (final f in task.files)
        if (f.isDirectory &&
            (f.status == TransferFileStatus.pending ||
                (f.status == TransferFileStatus.done && needed.contains(f.path))))
          f,
    ];
    await makeFolders(folders);
    final failed = {
      for (final f in folders)
        if (f.status == TransferFileStatus.failed) f.path: f.note,
    };
    if (failed.containsKey('')) throw TransferFailure(TransferFailureKind.invalid, failed['']!);
    if (failed.isEmpty) return;
    for (final f in task.files) {
      if (f.isDirectory || f.status.isSettled) continue;
      for (var dir = _parent(f.path); dir.isNotEmpty; dir = _parent(dir)) {
        if (!failed.containsKey(dir)) continue;
        f
          ..status = TransferFileStatus.failed
          ..note = 'Its folder could not be made: ${failed[dir]}';
        host.changed(task, f);
        break;
      }
    }
  }

  static String _parent(String path) {
    final i = path.lastIndexOf('/');
    return i < 0 ? '' : path.substring(0, i);
  }

  Future<void> _copyFiles() async {
    final left = [
      for (final f in task.files)
        if (!f.isDirectory &&
            (f.status == TransferFileStatus.pending ||
                f.status == TransferFileStatus.active ||
                f.status == TransferFileStatus.finishing))
          f,
    ];
    if (left.isEmpty) return;
    host.setPhase(task, TransferPhase.transferring);
    // Two names this computer may take for one are not copied at once, so
    // that the first of them is the one that is kept.
    final folded = <String, int>{};
    if (left.length > 1) {
      for (final f in left) {
        folded.update(f.path.toLowerCase(), (n) => n + 1, ifAbsent: () => 1);
      }
    }
    final running = HashSet<Future<void>>.identity();
    Object? fatal;
    for (final f in left) {
      if (fatal != null) break;
      run.check();
      final alone = left.length == 1 || f.size >= largeFile || folded[f.path.toLowerCase()]! > 1;
      while (running.length >= (alone ? 1 : _lanes)) {
        await Future.any(running);
      }
      if (fatal != null) break;
      late final Future<void> one;
      one = _copyOne(f)
          .catchError((Object e) {
            // Ends the transfer: the other lanes stop as well.
            fatal ??= e;
            run.stop(e);
          })
          .whenComplete(() => running.remove(one));
      running.add(one);
      if (alone) await one;
    }
    await Future.wait(running.toList());
    if (fatal != null) throw fatal!;
  }

  Future<void> _copyOne(TransferFile f) async {
    task.currentFile = _shownName(f);
    try {
      await copy(f);
    } on TransferStopped {
      rethrow;
    } on Object catch (e) {
      final failure = TransferFailure.from(e, direction: task.direction, name: _shownName(f));
      if (!task.isDirectory || failure.endsTransfer) throw failure;
      transferLog.warn('A file of a folder failed', error: failure.message, context: {'transfer': task.id});
      f
        ..status = TransferFileStatus.failed
        ..note = failure.message;
      if (failure.needsRestart) setBytes(f, 0);
      host.changed(task, f);
    }
  }

  // --------------------------------------------------------- for the parts

  Future<void>? _placing;

  /// Runs [body] while no other file of this transfer is being put in place.
  Future<T> oneAtATime<T>(Future<T> Function() body) async {
    while (_placing != null) {
      await _placing;
    }
    final mine = Completer<void>();
    _placing = mine.future;
    try {
      return await body();
    } finally {
      _placing = null;
      mine.complete();
    }
  }

  /// A step of [f]. For a small file in a folder it is over before anyone
  /// sees it, and would only begin measuring the speed anew.
  void filePhase(TransferFile f, TransferPhase phase) {
    if (!task.isDirectory || f.size >= largeFile) host.setPhase(task, phase);
  }

  void setSize(TransferFile f, int size) {
    task.totalBytes += size - f.size;
    f.size = size;
  }

  void setBytes(TransferFile f, int bytes) {
    task.transferredBytes += bytes - f.transferred;
    f.transferred = bytes;
  }

  void finished(TransferFile f, TransferVerification verified) {
    f
      ..status = TransferFileStatus.done
      ..note = null;
    task.filesDone++;
    // The weakest check of any file counts for the whole.
    if (task.verification == TransferVerification.none ||
        verified == TransferVerification.sizeOnly ||
        verified == TransferVerification.size) {
      task.verification = verified;
    }
    host.changed(task, f);
  }

  /// Leaves out [f], which is in the task's files already and was counted.
  void skipFile(TransferFile f, String reason) {
    task
      ..totalBytes -= f.size
      ..transferredBytes -= f.transferred
      ..filesTotal -= 1;
    markSkipped(f, reason);
    host.changed(task, f);
  }

  /// Leaves out [f], just found.
  void markSkipped(TransferFile f, String reason) {
    f
      ..status = TransferFileStatus.skipped
      ..note = reason;
    task.skipped.add((path: sourcePath(f), reason: reason));
    transferLog.warn('Skipped an entry', context: {'transfer': task.id, 'reason': reason});
  }

  /// The full path of [f] on the side it is copied from.
  String sourcePath(TransferFile f);

  /// Remembers something about how the copy was made.
  void addNote(String text) {
    final old = task.note;
    if (old == null) {
      task.note = text;
    } else if (!old.contains(text)) {
      task.note = '$old $text';
    }
  }

  /// Ends the transfer when [TransferOptions.destination] is given and
  /// something else is there. Nothing of the copy stays behind.
  Future<void> checkDestination(TransferFile f) async {
    final expected = options.destination;
    if (expected == null || task.isDirectory || await destinationNow(f) == expected) return;
    await discardPartial(f);
    setBytes(f, 0);
    f.status = TransferFileStatus.pending;
    throw TransferFailure(
      TransferFailureKind.destinationChanged,
      expected.isNothing
          ? '"${printable(_shownName(f))}" is $destinationPlace now, and was not when the folders were compared.'
          : '"${printable(_shownName(f))}" $destinationPlace has changed since the folders were compared.',
    );
  }

  /// Settles what happens to [f], whose destination is taken by a file of
  /// [size] bytes modified at [modified] (seconds), as the policy says.
  /// [freeName] finds a name that is not taken.
  Future<void> decide(
    TransferFile f, {
    TransferConflictPolicy? policy,
    required int? size,
    required int? modified,
    required Future<String> Function() freeName,
  }) async {
    switch (policy ?? options.conflict) {
      case TransferConflictPolicy.overwrite:
        f.replaces = true;
      case TransferConflictPolicy.newer:
        final mine = f.modified;
        if (mine != null && modified != null && mine > modified) {
          f.replaces = true;
        } else {
          markSkipped(f, 'the one $destinationPlace is not older');
        }
      case TransferConflictPolicy.skip:
        markSkipped(f, 'already $destinationPlace');
      case TransferConflictPolicy.rename:
        final name = await freeName();
        f.targetName = name;
        if (!task.isDirectory) addNote('Saved as "${printable(name)}".');
      case TransferConflictPolicy.resume:
        if (size == f.size) {
          markSkipped(f, 'a file of the same size is already $destinationPlace');
        } else if (size != null && size > 0 && size < f.size) {
          f
            ..replaces = true
            ..appendFrom = size;
        } else {
          f.status = TransferFileStatus.conflict;
        }
      case TransferConflictPolicy.ask:
        f.status = TransferFileStatus.conflict;
    }
    if (f.status != TransferFileStatus.conflict) return;
    final at = modified == null ? null : DateTime.fromMillisecondsSinceEpoch(modified * 1000);
    task.taken[f.seq] = FileVersion(size: size, modified: at);
  }

  /// Compares the SHA-256 of a finished copy, not yet in place, with its
  /// source: one of them on this computer, the other on the server.
  Future<TransferVerification> verify(TransferFile f, {required String local, required String remote}) async {
    if (!options.verifyChecksum) return TransferVerification.size;
    if (!await host.mayRunCommands(task)) return TransferVerification.sizeOnly;
    filePhase(f, TransferPhase.verifying);
    try {
      // Reading a large file on a slow disk takes its time: 5 MB/s at worst.
      final timeout = Duration(seconds: 60 + f.size ~/ (5 << 20));
      final theirs = TransferChecksum.remote(run.connection, remote, timeout: timeout);
      final mine = TransferChecksum.local(local);
      final sums = await run.guard(Future.wait([theirs, mine]), patient: true);
      if (sums[0] == null) return TransferVerification.sizeOnly;
      if (sums[0] == sums[1]) return TransferVerification.sha256;
    } finally {
      filePhase(f, TransferPhase.transferring);
    }
    throw TransferFailure(
      TransferFailureKind.checksumMismatch,
      'The checksum of the copy does not match "${printable(_shownName(f))}".',
    );
  }

  /// The status of a folder just found. The first time, an interrupted
  /// listing begins again as a whole; later, each folder still to be listed
  /// is noted, or what is in it would be missing without a word.
  TransferFileStatus get unlisted => task.planned ? TransferFileStatus.active : TransferFileStatus.pending;

  /// All in [folder] is known, and stored.
  void listed(TransferFile folder) {
    if (folder.status != TransferFileStatus.active) return;
    folder.status = TransferFileStatus.pending;
    host.changed(task, folder);
  }

  TransferFailure tooDeep() => TransferFailure(
    TransferFailureKind.invalid,
    'Stopped: folders are nested more than ${host.maxDepth} levels deep.',
    action: 'Transfer a folder further down instead.',
  );

  TransferFailure tooMany() => TransferFailure(
    TransferFailureKind.invalid,
    'Stopped: the folder holds more than ${formatCount(host.maxEntries)} items.',
    action: 'Transfer smaller folders one at a time.',
  );

  /// `report.pdf` → `report (1).pdf`, the first name [taken] does not hold.
  static Future<String> freeName(String name, FutureOr<bool> Function(String name) taken) async {
    final ext = name.startsWith('.') ? '' : p.posix.extension(name);
    final stem = name.substring(0, name.length - ext.length);
    for (var i = 1; i < 1000; i++) {
      final candidate = '$stem ($i)$ext';
      if (!await taken(candidate)) return candidate;
    }
    return '$stem (${DateTime.now().millisecondsSinceEpoch})$ext';
  }

  /// Whether a mode gives nothing to the group or to others.
  static bool isPrivate(int? mode) => mode != null && mode & 0x3F == 0;

  /// Regular files are copied; so is a file of unknown type, from a server
  /// that does not send it.
  static bool isRegular(int? mode) {
    final type = (mode ?? 0) & 0xF000;
    return type == 0 || type == 0x8000;
  }

  static bool isFolder(int? mode) => (mode ?? 0) & 0xF000 == 0x4000;
  static bool isLink(int? mode) => (mode ?? 0) & 0xF000 == 0xA000;
}
