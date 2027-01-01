import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;

import '../../core/logging/app_logger.dart';
import '../../core/utilities/batches.dart';
import '../../core/utilities/format.dart';
import '../../domain/entities/entities.dart';
import 'remote_fs.dart';
import 'transfer_failure.dart';
import 'transfer_job.dart';
import 'transfer_partial.dart';
import 'transfer_task.dart';

/// Uploads. A file goes to a partial file of its own beside its destination
/// and takes the destination's place, with a rename, once it is complete:
/// what is there stays whole until then, also when the upload is cancelled
/// or fails.
///
/// Many writes are on their way at once, and a dropped connection may lose
/// any of them, so the end of a partial file on the server can have holes.
/// They never reach further back than [_window], so continuing goes back
/// that far.
class UploadJob extends TransferJob {
  UploadJob(super.host, super.task, super.run);

  static const _chunk = 32 << 10;

  /// Writes sent and not yet confirmed, all within this many bytes.
  static const _window = 64 * _chunk;

  @override
  String get destinationPlace => 'on the server';

  @override
  String sourcePath(TransferFile f) => joinTransferPath(p.context, task.localPath, f.path);

  String _target(TransferFile f) => _targetOf(task, f);

  static String _targetOf(TransferTask task, TransferFile f) {
    final path = joinTransferPath(posix, task.remotePath, f.path);
    return f.targetName == null ? path : posix.join(posix.dirname(path), f.targetName);
  }

  /// Beside [target], where the file really goes, and named after the
  /// source, so that it stays the same file when another name is chosen for
  /// the copy.
  static String _partial(TransferTask task, TransferFile f, String target) => posix.join(
    posix.dirname(target),
    TransferPartial.nameFor((task.id, f.seq), posix.basename(joinTransferPath(posix, task.remotePath, f.path))),
  );

  static String _backup(TransferTask task, TransferFile f, String target) =>
      posix.join(posix.dirname(target), TransferPartial.backupNameFor((task.id, f.seq), posix.basename(target)));

  static bool _isMissing(Object e) => e is SftpStatusError && e.code == SftpStatusCode.noSuchFile;

  static Future<SftpFileAttrs?> _lstat(SftpClient sftp, String path) async {
    try {
      return await sftp.stat(path, followLink: false);
    } on SftpStatusError catch (e) {
      if (_isMissing(e)) return null;
      rethrow;
    }
  }

  @override
  Future<int?> freeSpace() async {
    var dir = task.isDirectory ? task.remotePath : posix.dirname(task.remotePath);
    while (true) {
      try {
        return await run.guard(_free(sftp, dir));
      } on SftpStatusError catch (e) {
        final up = posix.dirname(dir);
        if (!_isMissing(e) || up == dir) return null;
        dir = up;
      } on SftpError {
        // Not every server can tell (an OpenSSH extension).
        run.check();
        return null;
      }
    }
  }

  static Future<int?> _free(SftpClient sftp, String dir) async {
    final s = await sftp.statvfs(dir);
    // Some network and virtual file systems report no size at all.
    if (s.totalBlocks == 0) return null;
    return s.freeBlocksForNonRoot * s.fundamentalBlockSize;
  }

  // ------------------------------------------------------------- planning

  TransferFailure _notRegular() =>
      TransferFailure(TransferFailureKind.invalid, 'Not uploaded: ${task.name} is not a regular file.');

  TransferFailure _gone(String path) =>
      TransferFailure(TransferFailureKind.notFound, 'This computer has no "${printable(p.basename(path))}" any more.');

  @override
  Future<void> planFile(TransferFile f) async {
    final st = await FileStat.stat(task.localPath);
    if (st.type == FileSystemEntityType.notFound) throw _gone(task.localPath);
    if (st.type != FileSystemEntityType.file) throw _notRegular();
    f
      ..size = st.size
      ..modified = epochSeconds(st.modified);
    await decideAgain(f, options.conflict);
  }

  @override
  Future<void> decideAgain(TransferFile f, TransferConflictPolicy policy) async {
    final target = joinTransferPath(posix, task.remotePath, f.path);
    if (await run.guard(_lstat(sftp, target)) == null) return;
    SftpFileAttrs? there;
    try {
      there = await run.guard(sftp.stat(target));
    } on SftpStatusError {
      // A dangling link: reported when copying begins.
    }
    await _decide(f, there, () => run.guard(_names(posix.dirname(target))), policy);
  }

  @override
  Future<void> discardPartial(TransferFile f) async {
    try {
      await run.guard(sftp.remove(_partial(task, f, _target(f))));
    } on SftpStatusError {
      // There was none.
    }
  }

  @override
  Future<TransferExpectation?> destinationNow(TransferFile f) async {
    final st = await run.guard(_lstat(sftp, _target(f)));
    if (st == null) return const TransferExpectation.nothing();
    if (st.size == null || !TransferJob.isRegular(st.mode?.value)) return null;
    return TransferExpectation.file(size: st.size!, modified: st.modifyTime);
  }

  Future<Set<String>> _names(String dir) async => {for (final n in await sftp.listdir(dir)) n.filename};

  Future<void> _decide(
    TransferFile f,
    SftpFileAttrs? there,
    Future<Set<String>> Function() names, [
    TransferConflictPolicy? policy,
  ]) => decide(
    f,
    policy: policy,
    size: TransferJob.isRegular(there?.mode?.value) ? there?.size : null,
    modified: there?.modifyTime,
    freeName: () async {
      final taken = await names();
      return TransferJob.freeName(posix.basename(_target(f)), taken.contains);
    },
  );

  @override
  Future<void> planFolder(TransferFile folder) async {
    final root = Directory(task.localPath);
    if (folder.path.isEmpty) {
      final st = await root.stat();
      if (st.type != FileSystemEntityType.directory) throw _gone(task.localPath);
      _describeFolder(folder, st);
      folder.replaces = await run.guard(fs.statOrNull(task.remotePath)) != null;
      await host.addFiles(task, [folder]);
    }
    final stack = [folder];
    while (stack.isNotEmpty) {
      run.check();
      final dir = stack.removeLast();
      final found = <TransferFile>[], below = <TransferFile>[];
      try {
        await _list(dir, found, below);
      } on FileSystemException catch (e) {
        if (dir.path.isEmpty) rethrow;
        dir
          ..status = TransferFileStatus.failed
          ..note = TransferFailure.from(e, direction: task.direction, name: p.basename(sourcePath(dir))).message;
        host.changed(task, dir);
        continue;
      }
      await host.addFiles(task, found);
      listed(dir);
      stack.addAll(below.reversed);
    }
  }

  void _describeFolder(TransferFile f, FileStat st) {
    f
      ..mode = host.keepPrivateModes ? st.mode & 0x1FF : null
      ..modified = epochSeconds(st.modified);
  }

  /// Adds what is in the folder [dir] to [found], and its folders to [below].
  Future<void> _list(TransferFile dir, List<TransferFile> found, List<TransferFile> below) async {
    // What the server has there already, asked for once for the whole folder.
    final there = <String, SftpFileAttrs>{};
    if (dir.replaces) {
      final remote = joinTransferPath(posix, task.remotePath, dir.path);
      try {
        for (final n in await run.guard(sftp.listdir(remote))) {
          there[n.filename] = n.attr;
        }
      } on SftpStatusError catch (e) {
        // Not there, or not to be read: writing to it will tell.
        if (_isMissing(e)) dir.replaces = false;
      }
    }
    final depth = dir.path.isEmpty ? 1 : dir.path.split('/').length + 1;
    await for (final e in Directory(sourcePath(dir)).list(followLinks: false)) {
      run.check();
      if (task.files.length + found.length > host.maxEntries) throw tooMany();
      final name = p.basename(e.path);
      final f = TransferFile(
        seq: task.files.length + found.length,
        path: dir.path.isEmpty ? name : '${dir.path}/$name',
        isDirectory: e is Directory,
        status: e is Directory ? unlisted : TransferFileStatus.pending,
      );
      found.add(f);
      if (e is Link) {
        markSkipped(f, 'a link');
        continue;
      }
      final st = await FileStat.stat(e.path);
      var existing = there[name];
      if (existing != null && TransferJob.isLink(existing.mode?.value)) {
        // Which kind of thing the link is to decides what can be done.
        try {
          existing = await run.guard(sftp.stat(joinTransferPath(posix, task.remotePath, f.path)));
        } on SftpStatusError {
          // Dangling: reported when copying begins.
        }
      }
      if (e is Directory) {
        if (depth > host.maxDepth) throw tooDeep();
        _describeFolder(f, st);
        f.replaces = existing != null;
        below.add(f);
        continue;
      }
      if (st.type != FileSystemEntityType.file) {
        // A pipe or socket: reading one may never end or never start.
        markSkipped(f, TransferTask.notRegularFile);
        continue;
      }
      f
        ..size = st.size
        ..modified = epochSeconds(st.modified);
      if (existing != null) await _decide(f, existing, () async => there.keys.toSet());
    }
  }

  // -------------------------------------------------------------- folders

  @override
  Future<void> makeFolders(List<TransferFile> folders) async {
    // Parents before what is in them; those on one level together.
    final levels = SplayTreeMap<int, List<TransferFile>>();
    for (final f in folders) {
      levels.putIfAbsent(f.path.isEmpty ? 0 : f.path.split('/').length, () => []).add(f);
    }
    for (final level in levels.values) {
      await inBatches(level, _makeFolder);
    }
  }

  Future<void> _makeFolder(TransferFile f) async {
    run.check();
    final remote = joinTransferPath(posix, task.remotePath, f.path);
    try {
      final there = await run.guard(fs.statOrNull(remote));
      if (there == null) {
        if (f.path.isEmpty) await run.guard(fs.mkdirs(posix.dirname(remote)));
        final private = host.keepPrivateModes && TransferJob.isPrivate(f.mode);
        await run.guard(sftp.mkdir(remote, private ? SftpFileAttrs(mode: SftpFileMode.value(f.mode! & 0x1C0)) : null));
      } else if (!there.isDirectory) {
        throw TransferFailure(
          TransferFailureKind.invalid,
          '"${printable(posix.basename(remote))}" is on the server and is not a folder.',
        );
      }
      f
        ..status = TransferFileStatus.done
        ..note = null;
    } on Object catch (e) {
      final failure = TransferFailure.from(e, direction: task.direction, name: posix.basename(remote));
      if (run.isStopped || failure.endsTransfer) rethrow;
      f
        ..status = TransferFileStatus.failed
        ..note = failure.message;
    }
    host.changed(task, f);
  }

  @override
  Future<void> finishFolder(TransferFile f) async {
    final mode = options.preservePermissions ? f.mode : null;
    final modified = options.preserveTimestamps ? f.modified : null;
    if (mode == null && modified == null) return;
    await _bestEffort(
      'a folder’s time and permissions',
      () => sftp.setStat(
        joinTransferPath(posix, task.remotePath, f.path),
        SftpFileAttrs(mode: mode == null ? null : SftpFileMode.value(mode), accessTime: modified, modifyTime: modified),
      ),
    );
  }

  /// For what a server may refuse without the copy being any worse.
  Future<void> _bestEffort(String what, Future<void> Function() request) async {
    try {
      await run.guard(request());
    } on SftpStatusError catch (e) {
      transferLog.event('Could not keep $what', {'transfer': task.id, 'error': e.message});
    }
  }

  // ---------------------------------------------------------------- files

  /// What is at the destination of each file, links followed.
  final _confirmed = <int, SftpFileAttrs>{};

  void _close(SftpFile handle) => unawaited(handle.close().catchError((Object _) {}));

  Future<SftpFile> _open(String path, SftpFileOpenMode mode) => run.guard(sftp.open(path, mode: mode), late: _close);

  @override
  Future<void> copy(TransferFile f) async {
    final local = sourcePath(f);
    final st = await FileStat.stat(local);
    if (st.type == FileSystemEntityType.notFound) throw _gone(local);
    if (st.type != FileSystemEntityType.file) {
      if (!task.isDirectory) throw _notRegular();
      return skipFile(f, TransferTask.notRegularFile);
    }
    final target = await _resolve(f);
    final wasFinishing = f.status == TransferFileStatus.finishing;
    SftpFile? handle;
    if (f.status != TransferFileStatus.pending && !f.inPlace) {
      if (await _wasPlaced(f, st, target)) return;
      if (st.size != f.size || epochSeconds(st.modified) != f.modified) throw _changed(f, 'since the upload began');
      handle = await _reopen(f, target, local);
    }
    handle ??= await _begin(f, st, target);
    if (handle == null) return;
    try {
      host.setPhase(task, TransferPhase.transferring);
      await _write(f, handle, local);
      final now = await FileStat.stat(local);
      // A file that has grown, as a log does, is taken as it was when the
      // upload began.
      if (now.size < f.size || (now.size == f.size && epochSeconds(now.modified) != f.modified)) {
        throw _changed(f, 'while it was uploaded');
      }
      final sent = await run.guard(handle.stat());
      if (sent.size != null && sent.size != f.size) {
        throw TransferFailure(
          TransferFailureKind.server,
          'The server holds ${formatBytes(sent.size!)} of ${formatBytes(f.size)} of "${printable(posix.basename(target))}".',
        );
      }
    } on SftpStatusError catch (e) {
      // OpenSSH reports a full disk as a plain failure.
      if (e.code == SftpStatusCode.failure) await _explainFailedWrite(target);
      rethrow;
    } finally {
      final closing = handle.close().catchError((Object _) {});
      if (!run.isStopped) await run.guard(closing);
    }
    await _finish(f, target, local);
    if (wasFinishing && f.status == TransferFileStatus.done) await _dropBackup(f, target);
  }

  TransferFailure _changed(TransferFile f, String when) => TransferFailure(
    TransferFailureKind.sourceChanged,
    '"${printable(p.basename(sourcePath(f)))}" changed on this computer $when.',
  );

  Future<void> _explainFailedWrite(String target) async {
    final int? free;
    try {
      free = await run.guard(_free(sftp, posix.dirname(target)));
    } on SftpError {
      return;
    }
    if (free == null || free >= _window) return;
    throw TransferFailure(
      TransferFailureKind.noSpace,
      'The server has no space left for "${printable(posix.basename(target))}".',
    );
  }

  /// The file a write to the destination reaches: with a link there, what
  /// it points to is replaced, and the link stays.
  Future<String> _resolve(TransferFile f) async {
    final target = _target(f);
    if (!f.replaces) return target;
    final st = await run.guard(_lstat(sftp, target));
    if (st == null) return target;
    if (!TransferJob.isLink(st.mode?.value)) {
      _confirmed[f.seq] = st;
      return target;
    }
    await _refuseForeignLink(target, st);
    try {
      final path = await run.guard(sftp.absolute(target));
      _confirmed[f.seq] = await run.guard(sftp.stat(path));
      return path;
    } on SftpStatusError catch (e) {
      throw TransferFailure(
        TransferFailureKind.invalid,
        '"${printable(posix.basename(target))}" on the server is a link to something that cannot be opened.',
        detail: e.message,
      );
    }
  }

  /// In a folder everyone may write to, such as /tmp, a link of somebody else
  /// may be a trap that leads the upload to a file of the user. Linux does
  /// not follow such a link either, but would not notice here, where the
  /// path it leads to is used.
  Future<void> _refuseForeignLink(String target, SftpFileAttrs link) async {
    final dir = await run.guard(sftp.stat(posix.dirname(target)));
    if ((dir.mode?.value ?? 0) & 0x2 == 0 || link.userID == null || link.userID == dir.userID) return;
    // The folder a session begins in is the user's own.
    if (link.userID == (await run.guard(sftp.stat('.'))).userID) return;
    throw TransferFailure(
      TransferFailureKind.invalid,
      'Not written: "${printable(posix.basename(target))}" on the server is a link that belongs to another user, '
      'in a folder everyone may write to.',
      action: 'Remove the link or choose another folder.',
    );
  }

  /// Something is at the destination that was not there when the transfer
  /// was planned.
  void _taken(TransferFile f, {String? note}) {
    f
      ..status = TransferFileStatus.conflict
      ..note = note;
    host.changed(task, f);
  }

  /// Creates the partial file and returns it open; null when [f] is not to
  /// be copied.
  Future<SftpFile?> _begin(TransferFile f, FileStat st, String target) async {
    final there = _confirmed[f.seq];
    if (TransferJob.isFolder(there?.mode?.value)) {
      throw TransferFailure(
        TransferFailureKind.invalid,
        '"${printable(posix.basename(target))}" is a folder on the server.',
      );
    }
    setSize(f, st.size);
    setBytes(f, 0);
    // Begun before: what is there is what this upload has made of it.
    final again = f.inPlace;
    f
      ..modified = epochSeconds(st.modified)
      ..inPlace = false;
    if (f.appendFrom != null) return _beginAppending(f, target);

    final partial = _partial(task, f, target);
    const create = SftpFileOpenMode.create;
    final exclusive = create | SftpFileOpenMode.write | SftpFileOpenMode.exclusive;
    SftpFile handle;
    try {
      try {
        handle = await _open(partial, exclusive);
      } on SftpStatusError catch (e) {
        if (e.code == SftpStatusCode.permissionDenied || _isMissing(e)) rethrow;
        // The name is this file's alone, so what is there was left by an
        // earlier attempt.
        if (await run.guard(_lstat(sftp, partial)) == null) rethrow;
        await run.guard(sftp.remove(partial));
        handle = await _open(partial, exclusive);
      }
    } on SftpStatusError catch (e) {
      if (e.code != SftpStatusCode.permissionDenied || there == null) rethrow;
      if (!again) await checkDestination(f);
      return _beginInPlace(f, target);
    }
    final usual = (await run.guard(handle.stat())).mode?.value;
    final mine = st.mode & 0x1FF;
    if (there?.mode != null) {
      // A file that is replaced keeps its permissions, as with OpenSSH.
      f.mode = there!.mode!.value & 0x1FF;
    } else if (!host.keepPrivateModes || usual == null) {
      f.mode = usual == null ? null : usual & 0x1FF;
    } else if (options.preservePermissions) {
      f.mode = mine;
    } else {
      // The source's, as far as the server's umask lets new files have
      // them. It shows in the read bits: files are made without execute.
      final allowed = (usual & 0x1FF) | ((usual & 0x124) >> 2);
      f.mode = mine & allowed;
    }
    // Nobody else reads it before it is complete.
    if (usual != null) {
      await _bestEffort(
        'a partial file private',
        () => handle.setStat(SftpFileAttrs(mode: const SftpFileMode.value(0x180))),
      );
    }
    f.status = TransferFileStatus.active;
    await _stored(f);
    return handle;
  }

  /// The folder takes no new files, but the file there can be written to:
  /// the only way left, and one that cannot be taken back.
  Future<SftpFile> _beginInPlace(TransferFile f, String target) async {
    f.inPlace = true;
    addNote(
      'Written straight into the file on the server, as its folder takes no new files: '
      'if it stops, it starts over and the file there is incomplete until then.',
    );
    final handle = await _open(target, SftpFileOpenMode.write | SftpFileOpenMode.truncate);
    f
      ..mode = null
      ..status = TransferFileStatus.active;
    await _stored(f);
    return handle;
  }

  /// Checks that the file at the destination is the beginning of the one
  /// here, to continue it.
  Future<SftpFile?> _beginAppending(TransferFile f, String target) async {
    final there = _confirmed[f.seq]?.size;
    if (there == null || there != f.appendFrom || there >= f.size) {
      _notABeginning(f);
      return null;
    }
    final handle = await _open(target, SftpFileOpenMode.read | SftpFileOpenMode.write);
    if (!await _matches(f, handle, sourcePath(f), there, alsoStart: true)) {
      _close(handle);
      _notABeginning(f);
      return null;
    }
    setBytes(f, there);
    f
      ..mode = null
      ..status = TransferFileStatus.active;
    await _stored(f);
    return handle;
  }

  void _notABeginning(TransferFile f) {
    f
      ..appendFrom = null
      ..replaces = false;
    _taken(f, note: 'it is not the beginning of the one on this computer');
  }

  Future<void> _stored(TransferFile f) async {
    if (task.isDirectory && f.size < TransferJob.largeFile) {
      host.changed(task, f);
    } else {
      await host.saveNow(task, f);
    }
  }

  /// Sees to an upload that was stopped while its file was put in place:
  /// true when it is there.
  Future<bool> _wasPlaced(TransferFile f, FileStat st, String target) async {
    if (f.status != TransferFileStatus.finishing || f.appendFrom != null) return false;
    final there = await run.guard(_lstat(sftp, target));
    if (there == null && f.replaces) {
      // The old file is still put aside. It comes back at once: the new one
      // may never follow.
      final backup = _backup(task, f, target);
      if (await run.guard(_lstat(sftp, backup)) != null) await run.guard(sftp.rename(backup, target));
    }
    if (await run.guard(_lstat(sftp, _partial(task, f, target))) != null) return false;
    if (there == null || there.size != f.size) return false;
    if (st.size == f.size && epochSeconds(st.modified) == f.modified) {
      // The file that was to be replaced may have the same size.
      final handle = await _open(target, SftpFileOpenMode.read);
      try {
        if (!await _matches(f, handle, sourcePath(f), f.size, alsoStart: true)) return false;
      } finally {
        _close(handle);
      }
    } else if (f.replaces && (!options.preserveTimestamps || there.modifyTime != f.modified)) {
      return false;
    }
    await _dropBackup(f, target);
    setBytes(f, f.size);
    finished(f, TransferVerification.size);
    return true;
  }

  /// Opens the partial file at the point from which copying goes on; null
  /// when it has to start over.
  Future<SftpFile?> _reopen(TransferFile f, String target, String local) async {
    filePhase(f, TransferPhase.validating);
    final base = f.appendFrom ?? 0;
    final path = f.appendFrom == null ? _partial(task, f, target) : target;
    final there = await run.guard(_lstat(sftp, path));
    // Anything else, such as a link put in its place, would lead the writes
    // to another file.
    if (there == null || !TransferJob.isRegular(there.mode?.value)) {
      if (f.appendFrom != null) throw _notTheBeginning(target);
      addNote('The partial file was gone, so copying began again.');
      return null;
    }
    final handle = await _open(path, SftpFileOpenMode.read | SftpFileOpenMode.write);
    try {
      final length = (await run.guard(handle.stat())).size ?? 0;
      // What the server confirmed is there; past that, anything within the
      // window may be missing.
      final safe = max(f.transferred <= length ? f.transferred : 0, length - _window);
      final at = safe.clamp(base, max(base, f.size)).toInt();
      // Before anything is cut off or written over.
      if (f.appendFrom != null) {
        // The user's own file, which may have been added to meanwhile.
        final ours = length >= base && length <= f.size && await _matches(f, handle, local, at);
        if (!ours || !await _isOurs(handle, local, at, length)) throw _notTheBeginning(target);
      } else if (!await _matches(f, handle, local, at)) {
        addNote('The partial file on the server did not match the file here, so copying began again.');
        _close(handle);
        return null;
      }
      try {
        if (length > at) await run.guard(handle.setStat(SftpFileAttrs(size: at)));
      } on SftpStatusError {
        // Not every server can. What is there is written over anyway, unless
        // it is longer than the whole file.
        if (length > f.size) rethrow;
      }
      setBytes(f, at);
      f.status = TransferFileStatus.active;
      if (at > 0) host.continued(task);
      return handle;
    } on Object {
      _close(handle);
      rethrow;
    }
  }

  TransferFailure _notTheBeginning(String target) => TransferFailure(
    TransferFailureKind.damagedPartial,
    '"${printable(posix.basename(target))}" is no longer the beginning of the file on this computer.',
  );

  /// Whether what [handle] holds from [from] to [to] was sent from the file
  /// here: the same bytes, or zeros where a write was lost.
  Future<bool> _isOurs(SftpFile handle, String local, int from, int to) =>
      from >= to ? Future.value(true) : run.guard(_wasSent(handle, local, from, to));

  static Future<bool> _wasSent(SftpFile handle, String local, int from, int to) async {
    final theirs = await handle.readBytes(length: to - from, offset: from);
    final file = await File(local).open();
    try {
      final mine = await readLocalRange(file, from, to - from);
      if (mine.length != theirs.length) return false;
      for (var i = 0; i < mine.length; i++) {
        if (theirs[i] != mine[i] && theirs[i] != 0) return false;
      }
      return true;
    } finally {
      await file.close();
    }
  }

  /// Whether the last bytes of the first [at] of what [handle] holds (and
  /// with [alsoStart], its first) are those of the file here.
  Future<bool> _matches(TransferFile f, SftpFile handle, String local, int at, {bool alsoStart = false}) async {
    if (at == 0) return true;
    final tail = min(at, transferTailLength);
    final file = await File(local).open();
    try {
      for (final offset in {if (alsoStart) 0, at - tail}) {
        final theirs = await run.guard(handle.readBytes(length: tail, offset: offset));
        if (!sameBytes(await readLocalRange(file, offset, tail), theirs)) return false;
      }
      return true;
    } finally {
      await file.close();
    }
  }

  /// Sends the rest of the file, and waits until the server has all of it.
  Future<void> _write(TransferFile f, SftpFile handle, String local) async {
    final file = await File(local).open();
    final sent = Queue<(int, Future<void>)>();
    var pos = f.transferred;
    try {
      await file.setPosition(pos);
      while (true) {
        while (pos < f.size && sent.length * _chunk < _window) {
          final chunk = await file.read(min(_chunk, f.size - pos));
          if (chunk.isEmpty) throw _changed(f, 'while it was uploaded');
          final write = handle.writeBytes(chunk, offset: pos, chunkSize: chunk.length, maxPendingRequests: 1);
          // Its failure is seen when its turn comes.
          write.ignore();
          pos += chunk.length;
          sent.add((pos, write));
        }
        if (sent.isEmpty) return;
        final (end, write) = sent.removeFirst();
        await run.guard(write);
        final bytes = end - f.transferred;
        setBytes(f, end);
        host.moved(task, f, bytes);
      }
    } finally {
      await file.close();
    }
  }

  Future<void> _finish(TransferFile f, String target, String local) async {
    final direct = f.inPlace || f.appendFrom != null;
    final path = direct ? target : _partial(task, f, target);
    final verified = await verify(f, local: local, remote: path);
    filePhase(f, TransferPhase.finishing);
    final there = _confirmed[f.seq];
    if (!direct && there?.userID != null && there?.groupID != null) {
      final mine = await run.guard(sftp.stat(path));
      if (mine.userID != there!.userID || mine.groupID != there.groupID) {
        await _bestEffort(
          'the owner of a replaced file',
          () => sftp.setStat(path, SftpFileAttrs(userID: there.userID, groupID: there.groupID)),
        );
      }
    }
    final mode = f.mode;
    final modified = options.preserveTimestamps ? f.modified : null;
    if (mode != null) {
      await _bestEffort('permissions', () => sftp.setStat(path, SftpFileAttrs(mode: SftpFileMode.value(mode))));
    }
    if (modified != null) {
      await _bestEffort(
        'a modification time',
        () => sftp.setStat(path, SftpFileAttrs(accessTime: modified, modifyTime: modified)),
      );
    }
    if (!direct) {
      f.status = TransferFileStatus.finishing;
      await _stored(f);
      await checkDestination(f);
      if (!f.replaces && await run.guard(_lstat(sftp, target)) != null) return _taken(f);
      await _place(f, path, target);
    }
    finished(f, verified);
    host.setPhase(task, TransferPhase.transferring);
  }

  /// Renames the partial file to its destination. OpenSSH does that in one
  /// step; with other servers, what is there is put aside first and brought
  /// back should the second step fail.
  Future<void> _place(TransferFile f, String partial, String target) async {
    try {
      await run.guard(sftp.rename(partial, target));
      return;
    } on SftpStatusError catch (e) {
      if (!f.replaces || e.code == SftpStatusCode.permissionDenied) rethrow;
    }
    if (await run.guard(_lstat(sftp, target)) == null) {
      await run.guard(sftp.rename(partial, target));
      return;
    }
    final backup = _backup(task, f, target);
    await run.guard(sftp.rename(target, backup));
    try {
      await run.guard(sftp.rename(partial, target));
    } on SftpStatusError {
      await run.guard(sftp.rename(backup, target));
      rethrow;
    }
    await _bestEffort('order after a replacement', () => sftp.remove(backup));
  }

  /// Removes the file put aside by [_place] when the connection dropped
  /// before that could be done.
  Future<void> _dropBackup(TransferFile f, String target) async {
    if (!f.replaces) return;
    final backup = _backup(task, f, target);
    if (await run.guard(_lstat(sftp, backup)) != null) {
      await _bestEffort('order after a replacement', () => sftp.remove(backup));
    }
  }

  /// Removes what an unfinished upload of [files] left on the server, and
  /// nothing else.
  static Future<void> discard(SftpClient sftp, TransferTask task, Iterable<TransferFile> files) async {
    await inBatches(files.where((f) => f.mayHavePartial && !f.inPlace).toList(), (f) async {
      var target = _targetOf(task, f);
      try {
        if (f.replaces && TransferJob.isLink((await _lstat(sftp, target))?.mode?.value)) {
          target = await sftp.absolute(target);
        }
        final base = f.appendFrom;
        if (base != null) {
          // Continued a file that was there: give it back as it was.
          if (f.status == TransferFileStatus.conflict) return;
          await _giveBack(sftp, target, f, base, joinTransferPath(p.context, task.localPath, f.path));
          return;
        }
        final backup = _backup(task, f, target);
        // Stopped between the two renames: the old file comes back first.
        if (f.status == TransferFileStatus.finishing &&
            await _lstat(sftp, target) == null &&
            await _lstat(sftp, backup) != null) {
          await sftp.rename(backup, target);
        }
        await sftp.remove(_partial(task, f, target));
      } on SftpStatusError catch (e) {
        if (!_isMissing(e)) {
          transferLog.warn('Could not remove a partial file', error: e.message, context: {'transfer': task.id});
        }
      }
    });
  }

  /// Cuts what was added to the user's file at [target] off again, unless
  /// the file is another by now or somebody else has added to it.
  static Future<void> _giveBack(SftpClient sftp, String target, TransferFile f, int base, String local) async {
    final st = await _lstat(sftp, target);
    if (st == null || !TransferJob.isRegular(st.mode?.value)) return;
    final handle = await sftp.open(target, mode: SftpFileOpenMode.read | SftpFileOpenMode.write);
    try {
      final length = (await handle.stat()).size ?? 0;
      if (length <= base) return;
      var ours = false;
      if (length <= f.size) {
        try {
          ours = await _wasSent(handle, local, max(base, length - transferTailLength), length);
        } on FileSystemException {
          // Nothing to compare with any more.
          ours = length == f.transferred;
        }
      }
      if (ours) {
        await handle.setStat(SftpFileAttrs(size: base));
      } else {
        transferLog.event('Left a file that has changed since it was continued', {'length': length});
      }
    } finally {
      await handle.close();
    }
  }
}
