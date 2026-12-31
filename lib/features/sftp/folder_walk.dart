import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;

/// One entry as a walk sees it: metadata only, links not followed.
class SizeWalkEntry {
  const SizeWalkEntry({
    required this.name,
    required this.kind,
    this.size = 0,
    this.modified,
    this.mode,
    this.uid,
    this.gid,
  });
  final String name;
  final SizeWalkKind kind;
  final int size;
  final DateTime? modified;

  /// Permission bits, with setuid, setgid and sticky.
  final int? mode;

  /// Numeric owner and group, where the server gives them.
  final int? uid;
  final int? gid;
}

enum SizeWalkKind { file, directory, symlink, other }

/// Lists one folder for a walk. Implementations never follow links and
/// never open a file: only the listing's metadata is used.
abstract interface class SizeWalkSource {
  Future<List<SizeWalkEntry>> listForSize(String dir);
  String join(String dir, String name);
}

/// Reads a remote folder over SFTP. One `READDIR` round trip per folder,
/// no `stat` per entry: the listing already carries type and size.
class SftpSizeWalkSource implements SizeWalkSource {
  SftpSizeWalkSource(this.client);
  final SftpClient client;

  @override
  Future<List<SizeWalkEntry>> listForSize(String dir) async {
    final names = await client.listdir(dir);
    return [
      for (final n in names)
        if (n.filename != '.' &&
            n.filename != '..' &&
            n.filename.isNotEmpty &&
            !n.filename.contains('/') &&
            !n.filename.contains('\u0000'))
          SizeWalkEntry(
            name: n.filename,
            kind: n.attr.isSymbolicLink
                ? SizeWalkKind.symlink
                : n.attr.isDirectory
                ? SizeWalkKind.directory
                : n.attr.isFile
                ? SizeWalkKind.file
                : SizeWalkKind.other,
            size: n.attr.size ?? 0,
            modified: switch (n.attr.modifyTime) {
              null => null,
              final t => DateTime.fromMillisecondsSinceEpoch(t * 1000),
            },
            mode: switch (n.attr.mode) {
              null => null,
              final m => m.value & 0xFFF,
            },
            uid: n.attr.userID,
            gid: n.attr.groupID,
          ),
    ];
  }

  @override
  String join(String dir, String name) => p.posix.join(dir, name);
}

/// Reads a local folder. `followLinks: false`, so a link is reported as a
/// link and never walked into.
class LocalSizeWalkSource implements SizeWalkSource {
  const LocalSizeWalkSource();

  @override
  Future<List<SizeWalkEntry>> listForSize(String dir) async {
    final out = <SizeWalkEntry>[];
    await for (final e in Directory(dir).list(followLinks: false)) {
      final name = p.basename(e.path);
      if (e is Link) {
        out.add(SizeWalkEntry(name: name, kind: SizeWalkKind.symlink));
      } else if (e is Directory) {
        out.add(SizeWalkEntry(name: name, kind: SizeWalkKind.directory));
      } else if (e is File) {
        FileStat? stat;
        try {
          stat = await e.stat();
        } on FileSystemException {
          stat = null;
        }
        final known = stat != null && stat.type != FileSystemEntityType.notFound;
        out.add(
          SizeWalkEntry(
            name: name,
            kind: !known || stat.type == FileSystemEntityType.file ? SizeWalkKind.file : SizeWalkKind.other,
            size: known ? stat.size : 0,
            modified: known ? stat.modified : null,
            mode: known && !Platform.isWindows ? stat.mode & 0xFFF : null,
          ),
        );
      }
    }
    return out;
  }

  @override
  String join(String dir, String name) => p.join(dir, name);
}

/// Stops a running walk, or anything else that asks it between two steps.
class SizeCancellation {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

/// Visits everything inside a folder, breadth first: the one walk behind
/// folder sizes and searching.
///
/// * One listing per folder, no file is opened.
/// * Links are reported and never followed, so a link loop cannot recurse;
///   a path seen twice is skipped as well, and depth is capped.
/// * Up to [parallel] folders are listed at a time.
class FolderWalk {
  const FolderWalk({required this.source, this.parallel = 4, this.maxDepth = 256});

  final SizeWalkSource source;
  final int parallel;
  final int maxDepth;

  /// Calls [onEntry] with each entry and the folder it is in. Folders that
  /// cannot be read are added to [unreadable]. Completes when all is
  /// visited, or soon after [cancellation]: folders being listed at that
  /// moment are waited for.
  Future<({Object? rootError})> run(
    String root, {
    required SizeCancellation cancellation,
    required List<String> unreadable,
    required void Function(String dir, SizeWalkEntry entry) onEntry,
    void Function(String dir)? onFolder,
    void Function()? onFolderDone,
  }) async {
    final seen = <String>{root};
    final queue = Queue<(String, int)>()..add((root, 0));
    Object? rootError;

    Future<void> visit(String dir, int depth) async {
      onFolder?.call(dir);
      final List<SizeWalkEntry> entries;
      try {
        entries = await source.listForSize(dir);
      } on Object catch (e) {
        dir == root ? rootError = e : unreadable.add(dir);
        return;
      }
      for (final e in entries) {
        if (cancellation.isCancelled) return;
        if (e.kind == SizeWalkKind.directory) {
          final child = source.join(dir, e.name);
          if (depth + 1 > maxDepth || !seen.add(child)) {
            unreadable.add(child);
            continue;
          }
          queue.add((child, depth + 1));
        }
        onEntry(dir, e);
      }
      onFolderDone?.call();
    }

    final running = <Future<void>>{};
    while ((queue.isNotEmpty || running.isNotEmpty) && !cancellation.isCancelled) {
      while (queue.isNotEmpty && running.length < parallel) {
        final (dir, depth) = queue.removeFirst();
        late final Future<void> f;
        f = visit(dir, depth).whenComplete(() => running.remove(f));
        running.add(f);
      }
      if (running.isNotEmpty) await Future.any(running);
    }
    if (running.isNotEmpty) await Future.wait(running);
    return (rootError: rootError);
  }
}
