import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;

import '../../core/errors/app_exception.dart';
import '../../core/logging/app_logger.dart';
import '../../core/platform/local_files.dart';
import '../../core/security/path_guard.dart';
import '../../core/utilities/batches.dart';
import '../../core/utilities/format.dart';
import '../../domain/entities/entities.dart';
import 'remote_fs.dart';
import 'transfer_failure.dart';
import 'transfer_job.dart';
import 'transfer_partial.dart';
import 'transfer_task.dart';

/// Downloads. A file arrives in a partial file of its own beside its
/// destination, written from start to end without holes, so its length is
/// how much there is of it. Only a complete one takes the place of the
/// destination, with a rename.
class DownloadJob extends TransferJob {
  DownloadJob(super.host, super.task, super.run);

  /// How much may be lost to a power cut: the file is forced to disk this
  /// often.
  static const _syncEvery = 32 << 20;

  /// The most that is read of a file the server gives no size for, such as
  /// those in /proc.
  static const _unsizedLimit = 16 << 20;

  @override
  String get destinationPlace => 'on this computer';

  @override
  String sourcePath(TransferFile f) => joinTransferPath(posix, task.remotePath, f.path);

  String _target(TransferFile f) {
    final path = joinTransferPath(host.localContext, task.localPath, f.path);
    final name = f.targetName;
    return name == null ? path : host.localContext.join(host.localContext.dirname(path), name);
  }

  /// Named after the source, so that it stays the same file when another
  /// name is chosen for the copy.
  static String _partialOf(p.Context context, TransferTask task, TransferFile f) {
    final path = joinTransferPath(context, task.localPath, f.path);
    return context.join(context.dirname(path), TransferPartial.nameFor((task.id, f.seq), context.basename(path)));
  }

  String _partial(TransferFile f) => _partialOf(host.localContext, task, f);

  @override
  Future<int?> freeSpace() async {
    var dir = Directory(task.isDirectory ? task.localPath : p.dirname(task.localPath));
    while (!dir.existsSync() && dir.parent.path != dir.path) {
      dir = dir.parent;
    }
    return host.localFreeSpace(dir.path);
  }

  // ------------------------------------------------------------- planning

  TransferFailure _notRegular() =>
      TransferFailure(TransferFailureKind.invalid, 'Not downloaded: ${task.name} is not a regular file.');

  @override
  Future<void> planFile(TransferFile f) async {
    final st = await run.guard(sftp.stat(task.remotePath));
    if (!TransferJob.isRegular(st.mode?.value)) throw _notRegular();
    f
      ..size = st.size ?? 0
      ..modified = st.modifyTime;
    await _refuseLink(task.localPath);
    if (await host.localExists(task.localPath)) await _decide(f, task.localPath);
  }

  @override
  Future<void> decideAgain(TransferFile f, TransferConflictPolicy policy) async {
    final local = joinTransferPath(host.localContext, task.localPath, f.path);
    if (await host.localExists(local)) await _decide(f, local, policy);
  }

  @override
  Future<void> discardPartial(TransferFile f) async {
    final partial = File(_partial(f));
    if (await FileSystemEntity.type(partial.path, followLinks: false) == FileSystemEntityType.file) {
      await partial.delete();
    }
  }

  @override
  Future<TransferExpectation?> destinationNow(TransferFile f) async {
    final path = _target(f);
    return switch (await FileSystemEntity.type(path, followLinks: false)) {
      FileSystemEntityType.notFound => const TransferExpectation.nothing(),
      FileSystemEntityType.file => switch (await FileStat.stat(path)) {
        final st => TransferExpectation.file(size: st.size, modified: epochSeconds(st.modified)),
      },
      _ => null,
    };
  }

  Future<void> _decide(TransferFile f, String local, [TransferConflictPolicy? policy]) async {
    final there = await FileStat.stat(local);
    await decide(
      f,
      policy: policy,
      size: there.type == FileSystemEntityType.file ? there.size : null,
      modified: epochSeconds(there.modified),
      freeName: () => TransferJob.freeName(
        host.localContext.basename(local),
        (name) => host.localExists(host.localContext.join(host.localContext.dirname(local), name)),
      ),
    );
  }

  @override
  Future<void> planFolder(TransferFile folder) async {
    if (folder.path.isEmpty) {
      await _refuseLink(task.localPath);
      folder.replaces = await host.localExists(task.localPath);
      final st = await run.guard(sftp.stat(task.remotePath));
      folder
        ..mode = st.mode?.value
        ..modified = st.modifyTime;
      await Directory(task.localPath).create(recursive: true);
      folder.status = TransferFileStatus.done;
      if (!folder.replaces && host.keepPrivateModes && TransferJob.isPrivate(folder.mode)) {
        await host.restrict([task.localPath]);
      }
      await host.addFiles(task, [folder]);
    }
    // Depth first, with the folders still to be listed on a stack.
    final stack = [folder];
    while (stack.isNotEmpty) {
      run.check();
      final dir = stack.removeLast();
      final depth = dir.path.isEmpty ? 0 : dir.path.split('/').length;
      if (depth > host.maxDepth) throw tooDeep();
      final List<RemoteEntry> entries;
      try {
        entries = await run.guard(fs.list(sourcePath(dir)));
      } on Object catch (e) {
        final failure = TransferFailure.from(e, direction: task.direction, name: p.posix.basename(sourcePath(dir)));
        if (dir.path.isEmpty || failure.endsTransfer || run.isStopped) rethrow;
        dir
          ..status = TransferFileStatus.failed
          ..note = failure.message;
        host.changed(task, dir);
        continue;
      }
      final (found, below) = await _entries(dir, entries);
      if (task.files.length + found.length > host.maxEntries + 1) throw tooMany();
      await host.addFiles(task, found);
      listed(dir);
      stack.addAll(below.reversed);
    }
  }

  /// The [entries] of [dir] as files of the transfer, and the folders among
  /// them that are to be listed.
  Future<(List<TransferFile>, List<TransferFile>)> _entries(TransferFile dir, List<RemoteEntry> entries) async {
    // In name order, so which of two names this computer takes for one is
    // kept does not depend on how the server happened to list them.
    entries = [...entries]..sort((a, b) => a.name.compareTo(b.name));
    // A link is listed with its own size, not its target's.
    final links = entries.where((e) => e.isSymlink && !e.isDirectory).toList();
    final targets = await inBatches(links, (e) async {
      try {
        return await run.guard(sftp.stat(e.path));
      } on SftpStatusError {
        return null;
      }
    });
    final behind = {for (var i = 0; i < links.length; i++) links[i]: targets[i]};
    // Asked before anything is made here, so that a name landing on
    // something this download made under another name is noticed. In a
    // folder that was not there before, nothing was.
    final localDir = joinTransferPath(host.localContext, task.localPath, dir.path);
    final wasThere = dir.replaces && await Directory(localDir).exists();
    final found = <TransferFile>[], below = <TransferFile>[];
    for (final e in entries) {
      // Tens of thousands in one go would hold up the whole app.
      if (found.length % 500 == 499) {
        await Future<void>.delayed(Duration.zero);
        run.check();
      }
      final f = TransferFile(
        seq: task.files.length + found.length,
        path: dir.path.isEmpty ? e.name : '${dir.path}/${e.name}',
        isDirectory: e.isDirectory && !e.isSymlink,
        size: e.isDirectory ? 0 : e.size ?? 0,
        modified: e.modified == null ? null : epochSeconds(e.modified!),
        mode: e.isDirectory ? e.mode : null,
        status: e.isDirectory && !e.isSymlink ? unlisted : TransferFileStatus.pending,
      );
      found.add(f);
      final String local;
      try {
        // Names come from the server: never let one leave the target folder.
        local = PathGuard.child(localDir, e.name, context: host.localContext);
      } on AppException catch (err) {
        // A name this computer cannot take, such as "aux.c" on Windows:
        // left out, and the rest of the folder still comes.
        markSkipped(f, PathGuard.entryNameError(e.name, context: host.localContext) ?? err.message);
        continue;
      }
      if (e.isSymlink && e.isDirectory) {
        markSkipped(f, 'a link to a folder');
        continue;
      }
      final target = behind[e];
      if (e.isSymlink && target == null) {
        markSkipped(f, 'a link to something that cannot be read');
        continue;
      }
      if (!e.isDirectory && !TransferJob.isRegular(target?.mode?.value ?? e.mode)) {
        // A device, pipe or socket: reading one may never end or never start.
        markSkipped(f, TransferTask.notRegularFile);
        continue;
      }
      if (target != null) {
        f
          ..size = target.size ?? 0
          ..modified = target.modifyTime;
      }
      final exists = wasThere && await host.localExists(local);
      if (f.isDirectory) {
        f.replaces = exists;
        below.add(f);
      } else if (exists) {
        await _decide(f, local);
      }
    }
    return (found, below);
  }

  // -------------------------------------------------------------- folders

  @override
  Future<void> makeFolders(List<TransferFile> folders) async {
    // Folders only their owner may open on the server. Nobody else can read
    // what arrives in them.
    final private = <String>[];
    for (final f in folders) {
      run.check();
      final local = joinTransferPath(host.localContext, task.localPath, f.path);
      try {
        await _refuseLink(local);
        final type = await FileSystemEntity.type(local);
        if (type == FileSystemEntityType.notFound) {
          await Directory(local).create(recursive: f.path.isEmpty);
          if (host.keepPrivateModes && TransferJob.isPrivate(f.mode)) private.add(local);
        } else if (type != FileSystemEntityType.directory) {
          throw TransferFailure(TransferFailureKind.invalid, '${p.basename(local)} is there and is not a folder.');
        }
        f
          ..status = TransferFileStatus.done
          ..note = null;
      } on Object catch (e) {
        f
          ..status = TransferFileStatus.failed
          ..note = TransferFailure.from(e, direction: task.direction, name: p.basename(local)).message;
      }
      host.changed(task, f);
    }
    // Before any file arrives in them.
    for (var i = 0; i < private.length; i += 200) {
      await host.restrict(private.sublist(i, i + 200 > private.length ? private.length : i + 200));
    }
  }

  @override
  Future<void> finishFolder(TransferFile f) async {
    final local = joinTransferPath(host.localContext, task.localPath, f.path);
    if (options.preservePermissions && host.keepPrivateModes && f.mode != null) {
      LocalFileAttributes.chmod(local, f.mode!);
    }
    final modified = f.modified;
    if (options.preserveTimestamps && modified != null) {
      LocalFileAttributes.setFolderModified(local, DateTime.fromMillisecondsSinceEpoch(modified * 1000));
    }
  }

  // ---------------------------------------------------------------- files

  /// Refuses to write through a link already at [path]: it could point
  /// anywhere, such as a file elsewhere in the user's home folder.
  static Future<void> _refuseLink(String path) async {
    if (await FileSystemEntity.type(path, followLinks: false) == FileSystemEntityType.link) {
      throw TransferFailure(
        TransferFailureKind.invalid,
        'Not written: ${p.basename(path)} is a link.',
        action: 'Downloads never write through links. Remove the link or choose another folder.',
      );
    }
  }

  @override
  Future<void> copy(TransferFile f) async {
    final remote = sourcePath(f);
    // Links are followed, so this is what is read.
    final st = await run.guard(sftp.stat(remote));
    if (!TransferJob.isRegular(st.mode?.value)) {
      if (!task.isDirectory) throw _notRegular();
      return skipFile(f, TransferTask.notRegularFile);
    }
    if (st.size == null) {
      throw TransferFailure(
        TransferFailureKind.server,
        'The server did not give the size of ${posix.basename(remote)}.',
      );
    }
    var at = 0;
    if (f.status == TransferFileStatus.pending) {
      if (!await _begin(f, st)) return;
      at = f.transferred;
    } else {
      final from = await _resumeAt(f, st);
      if (from == null) return;
      at = from;
    }
    host.setPhase(task, TransferPhase.transferring);
    final handle = await run.guard(
      sftp.open(remote, mode: SftpFileOpenMode.read),
      late: (h) => unawaited(h.close().catchError((Object _) {})),
    );
    try {
      at = f.size == 0 ? await _readUnsized(f, handle, remote) : await _read(f, handle, at);
      final now = await run.guard(handle.stat());
      final size = now.size ?? f.size;
      if (at < f.size) {
        if (size < f.size) throw _changed(f, 'while it was downloaded');
        throw TransferFailure(
          TransferFailureKind.server,
          'The server ended "${printable(posix.basename(remote))}" early, at ${formatBytes(at)} of ${formatBytes(f.size)}.',
          action: 'Retry to continue from there.',
        );
      }
      // A file that has grown, as a log does, is taken as it was when the
      // download began.
      if (st.size != 0 && (size < f.size || (size == f.size && now.modifyTime != f.modified))) {
        throw _changed(f, 'while it was downloaded');
      }
    } finally {
      final closing = handle.close().catchError((Object _) {});
      if (!run.isStopped) await run.guard(closing);
    }
    await _finish(f, remote);
  }

  TransferFailure _changed(TransferFile f, String when) => TransferFailure(
    TransferFailureKind.sourceChanged,
    '"${printable(posix.basename(sourcePath(f)))}" changed on the server $when.',
  );

  /// Makes the partial file. Returns false when [f] is not to be copied.
  Future<bool> _begin(TransferFile f, SftpFileAttrs st) async {
    final local = _target(f);
    await _refuseLink(local);
    final there = await FileStat.stat(local);
    if (there.type == FileSystemEntityType.directory) {
      throw TransferFailure(TransferFailureKind.invalid, '${p.basename(local)} is a folder on this computer.');
    }
    if (!f.replaces && await host.localExists(local)) {
      _taken(f);
      return false;
    }
    setSize(f, st.size!);
    setBytes(f, 0);
    f
      ..modified = st.modifyTime
      ..synced = 0;
    if (f.appendFrom != null) return _beginAppending(f, local);

    final partial = File(_partial(f));
    // Exclusive: fails on anything that is there, a link included, rather
    // than writing through it. The name is this file's alone, so what is
    // there was left by an earlier attempt.
    if (await FileSystemEntity.type(partial.path, followLinks: false) == FileSystemEntityType.file) {
      await partial.delete();
    }
    await partial.create(exclusive: true);
    if (host.keepPrivateModes) {
      final usual = (await partial.stat()).mode & 0x1FF;
      final mode = st.mode?.value;
      if (options.preservePermissions && mode != null) {
        f.mode = mode & 0x1FF;
      } else {
        final kept = there.type == FileSystemEntityType.file ? there.mode & 0x1FF : usual;
        f.mode = TransferJob.isPrivate(mode) ? kept & 0x1C0 : kept;
      }
      // Nobody else reads it before it is complete.
      LocalFileAttributes.chmod(partial.path, 0x180);
    }
    f.status = TransferFileStatus.active;
    await _stored(f);
    return true;
  }

  /// Checks that the file at the destination is the beginning of the one on
  /// the server, to continue it.
  Future<bool> _beginAppending(TransferFile f, String local) async {
    final length = await File(local).length();
    if (length >= f.size || length != f.appendFrom || !await _matches(f, local, length, alsoStart: true)) {
      f
        ..appendFrom = null
        ..replaces = false;
      _taken(f, note: 'it is not the beginning of the one on the server');
      return false;
    }
    setBytes(f, length);
    f
      ..status = TransferFileStatus.active
      ..mode = null
      ..synced = length;
    await _stored(f);
    return true;
  }

  Future<void> _stored(TransferFile f) async {
    if (task.isDirectory && f.size < TransferJob.largeFile) {
      host.changed(task, f);
    } else {
      await host.saveNow(task, f);
    }
  }

  /// Something is at the destination that was not there when the transfer
  /// was planned.
  void _taken(TransferFile f, {String? note}) {
    if (task.isDirectory && _isTakenByThisDownload(f)) {
      // Another name from this download was saved there, as this computer's
      // file system does not tell the two apart (letter case, or accents
      // written another way). Never replaced without a word.
      return skipFile(f, 'another file of this download has the same name on this computer');
    }
    f
      ..status = TransferFileStatus.conflict
      ..note = note;
    host.changed(task, f);
  }

  bool _isTakenByThisDownload(TransferFile f) {
    final target = _target(f);
    final folded = target.toLowerCase();
    final dir = host.localContext.dirname(target);
    for (final other in task.files) {
      if (identical(other, f) || other.status != TransferFileStatus.done) continue;
      final path = joinTransferPath(host.localContext, task.localPath, other.path);
      if (path.toLowerCase() == folded) return true;
      if (path == target || host.localContext.dirname(path) != dir) continue;
      try {
        if (FileSystemEntity.identicalSync(path, target)) return true;
      } on FileSystemException {
        // Gone again.
      }
    }
    return false;
  }

  /// Where to go on reading, once the partial file is known to be the
  /// beginning of what the server has; null when [f] turned out to be
  /// complete, or is not to be copied.
  Future<int?> _resumeAt(TransferFile f, SftpFileAttrs st) async {
    filePhase(f, TransferPhase.validating);
    // The partial is kept: it is the only copy of what the server had.
    final sameSource = f.size == 0 || (st.size == f.size && st.modifyTime == f.modified);
    final target = _target(f);
    final path = f.appendFrom == null ? _partial(f) : target;
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (f.status == TransferFileStatus.finishing && type == FileSystemEntityType.notFound) {
      // Stopped between putting it in place and noting that.
      final there = await FileStat.stat(target);
      if (there.type == FileSystemEntityType.file &&
          there.size == f.size &&
          await _isTheCopy(f, target, there, sameSource: sameSource)) {
        setBytes(f, f.size);
        finished(f, TransferVerification.size);
        return null;
      }
    }
    if (!sameSource) throw _changed(f, 'since the download began');
    if (type == FileSystemEntityType.link) await _refuseLink(path);
    if (type != FileSystemEntityType.file) {
      addNote('The partial file was gone, so copying began again.');
      return await _begin(f, st) ? 0 : null;
    }
    final length = await File(path).length();
    // The user's own file, which may have been added to meanwhile.
    if (f.appendFrom != null && length > f.size) throw _notTheBeginning(target);
    // What was forced to disk is the second choice: after a power cut the
    // end of the file may hold anything.
    final whole = await _wholeUntil(path, f.synced, length > f.size ? f.size : length);
    for (final at in {whole, if (f.synced > 0 && f.appendFrom == null) f.synced}) {
      if (at > length || !await _matches(f, path, at)) continue;
      setBytes(f, at);
      if (f.synced > at) f.synced = at;
      f.status = TransferFileStatus.active;
      if (at > 0) host.continued(task);
      return at;
    }
    if (f.appendFrom != null) throw _notTheBeginning(target);
    addNote('The partial file did not match the one on the server, so copying began again.');
    return await _begin(f, st) ? f.transferred : null;
  }

  TransferFailure _notTheBeginning(String target) => TransferFailure(
    TransferFailureKind.damagedPartial,
    '"${p.basename(target)}" is no longer the beginning of the file on the server.',
  );

  /// Whether the file at [target], which has the size of [f], is its finished
  /// copy, and not the one that was to be replaced.
  Future<bool> _isTheCopy(TransferFile f, String target, FileStat there, {required bool sameSource}) async {
    if (sameSource) return _matches(f, target, f.size, alsoStart: true);
    return !f.replaces || (options.preserveTimestamps && epochSeconds(there.modified) == f.modified);
  }

  /// How far the file at [path] is whole between [from], what was forced to
  /// disk, and [to]. After a power cut a file system may have kept its length
  /// but not all blocks, which then read as zeros; one that was meant to be
  /// so is only copied again.
  static Future<int> _wholeUntil(String path, int from, int to) async {
    const block = 4096;
    if (from >= to) return to;
    final file = await File(path).open();
    try {
      var at = from - from % block;
      while (at + block <= to) {
        final chunk = await readLocalRange(file, at, 1 << 20);
        for (var i = 0; i + block <= chunk.length; i += block) {
          final words = Uint64List.sublistView(chunk, i, i + block);
          if (words.every((w) => w == 0)) return at + i;
        }
        if (chunk.length < 1 << 20) break;
        at += chunk.length;
      }
      return to;
    } finally {
      await file.close();
    }
  }

  /// Whether the last bytes of the first [at] of the file at [path] (and
  /// with [alsoStart], its first) are those the server has.
  Future<bool> _matches(TransferFile f, String path, int at, {bool alsoStart = false}) async {
    if (at == 0) return true;
    final tail = at < transferTailLength ? at : transferTailLength;
    final handle = await run.guard(
      sftp.open(sourcePath(f), mode: SftpFileOpenMode.read),
      late: (h) => unawaited(h.close().catchError((Object _) {})),
    );
    final file = await File(path).open();
    try {
      for (final offset in {if (alsoStart) 0, at - tail}) {
        final mine = await readLocalRange(file, offset, tail);
        final theirs = await run.guard(handle.readBytes(length: tail, offset: offset));
        if (!sameBytes(mine, theirs)) return false;
      }
      return true;
    } finally {
      await file.close();
      unawaited(handle.close().catchError((Object _) {}));
    }
  }

  /// Copies from [at] to the end. Returns how far it got.
  Future<int> _read(TransferFile f, SftpFile handle, int at) async {
    final path = f.appendFrom == null ? _partial(f) : _target(f);
    final file = await File(path).open(mode: FileMode.append);
    var pos = at;
    // Read one after the other: while a chunk is written, no more are asked
    // for, so a slow disk does not fill the memory.
    final chunks = StreamIterator<Uint8List>(handle.read(offset: at, length: f.size - at));
    try {
      if (await file.length() != at) await file.truncate(at);
      await file.setPosition(at);
      while (await run.guard(chunks.moveNext())) {
        final chunk = chunks.current;
        await file.writeFrom(chunk);
        pos += chunk.length;
        setBytes(f, pos);
        host.moved(task, f, chunk.length);
        if (pos - f.synced >= _syncEvery) {
          await file.flush();
          f.synced = pos;
        }
      }
      if (f.size >= TransferJob.largeFile || !task.isDirectory) {
        await file.flush();
        f.synced = pos;
      }
      return pos;
    } finally {
      // On a connection that hangs, neither ending comes back.
      unawaited(chunks.cancel().catchError((Object _) {}));
      if (pos - f.synced >= TransferJob.largeFile) {
        // Stopped on the way: safe on the disk until it goes on.
        try {
          await file.flush();
          f.synced = pos;
          host.changed(task, f);
        } on FileSystemException {
          // Whatever stopped it is the reason to give.
        }
      }
      await file.close();
    }
  }

  /// Some files, such as those in /proc, report no size and still have
  /// content. A file that really is empty ends at once.
  Future<int> _readUnsized(TransferFile f, SftpFile handle, String remote) async {
    final file = await File(_partial(f)).open(mode: FileMode.append);
    try {
      await file.truncate(0);
      while (true) {
        final chunk = await run.guard(handle.readBytes(length: 32 << 10, offset: f.transferred));
        if (chunk.isEmpty) return f.transferred;
        if (f.transferred + chunk.length > _unsizedLimit) {
          throw TransferFailure(
            TransferFailureKind.invalid,
            'The server reports no size for "${printable(posix.basename(remote))}", and it does not end.',
          );
        }
        await file.writeFrom(chunk);
        final pos = f.transferred + chunk.length;
        setSize(f, pos);
        setBytes(f, pos);
        host.moved(task, f, chunk.length);
      }
    } on Object {
      // There is nothing to compare a part of it with: it starts over.
      setSize(f, 0);
      setBytes(f, 0);
      rethrow;
    } finally {
      await file.close();
    }
  }

  Future<void> _finish(TransferFile f, String remote) async {
    final target = _target(f);
    final path = f.appendFrom == null ? _partial(f) : target;
    final length = await File(path).length();
    if (length != f.size) {
      throw TransferFailure(
        TransferFailureKind.localWrite,
        '"${p.basename(target)}" holds ${formatBytes(length)} of ${formatBytes(f.size)}.',
      );
    }
    final verified = await verify(f, local: path, remote: remote);
    filePhase(f, TransferPhase.finishing);
    final mode = f.mode;
    if (mode != null) LocalFileAttributes.chmod(path, mode);
    final modified = f.modified;
    if (options.preserveTimestamps && modified != null) {
      try {
        await File(path).setLastModified(DateTime.fromMillisecondsSinceEpoch(modified * 1000));
      } on FileSystemException catch (e) {
        transferLog.event('Could not keep a modification time', {'transfer': task.id, 'error': '${e.osError}'});
      }
    }
    if (f.appendFrom == null) {
      f.status = TransferFileStatus.finishing;
      await _stored(f);
      final placed = await oneAtATime(() async {
        await _refuseLink(target);
        await checkDestination(f);
        if (!f.replaces && await host.localExists(target)) {
          _taken(f);
          return false;
        }
        await _rename(path, target);
        return true;
      });
      if (!placed) {
        if (f.status == TransferFileStatus.skipped) await File(path).delete();
        return;
      }
    }
    finished(f, verified);
    host.setPhase(task, TransferPhase.transferring);
  }

  static Future<void> _rename(String from, String to) async {
    for (var attempt = 1; ; attempt++) {
      try {
        await File(from).rename(to);
        return;
      } on FileSystemException {
        // A virus scanner or an indexer may hold either for a moment.
        if (!Platform.isWindows || attempt == 5) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 100 * attempt));
      }
    }
  }

  /// Removes what an unfinished download of [files] left on this computer,
  /// and nothing else. Needs no connection.
  static Future<void> discard(TransferTask task, Iterable<TransferFile> files, p.Context context) async {
    for (final f in files) {
      if (!f.mayHavePartial) continue;
      final path = joinTransferPath(context, task.localPath, f.path);
      final target = f.targetName == null ? path : context.join(context.dirname(path), f.targetName);
      try {
        final base = f.appendFrom;
        if (base != null) {
          // Continued a file that was there: give it back as it was.
          if (f.status == TransferFileStatus.conflict) continue;
          final file = File(target);
          if (await FileSystemEntity.type(target, followLinks: false) != FileSystemEntityType.file) continue;
          final length = await file.length();
          if (length <= base) continue;
          if (length != f.transferred) {
            // Another file, or one somebody has added to.
            transferLog.event('Left a file that has changed since it was continued', {'length': length});
            continue;
          }
          final raf = await file.open(mode: FileMode.append);
          try {
            await raf.truncate(base);
          } finally {
            await raf.close();
          }
          continue;
        }
        final partial = _partialOf(context, task, f);
        if (await FileSystemEntity.type(partial, followLinks: false) == FileSystemEntityType.file) {
          await File(partial).delete();
        }
      } on FileSystemException catch (e) {
        transferLog.warn('Could not remove a partial file', error: '${e.osError}', context: {'transfer': task.id});
      }
    }
  }
}
