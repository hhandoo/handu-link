import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../core/errors/app_exception.dart';
import '../../core/platform/platform_info.dart';
import '../../core/security/path_guard.dart';
import '../../core/utilities/batches.dart';
import 'directory_size.dart';
import 'remote_fs.dart';

/// One row in a file pane, local or remote.
class FileEntry {
  const FileEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    this.isSymlink = false,
    this.size,
    this.modified,
    this.mode,
    this.owner,
    this.group,
    this.uid,
    this.gid,
    this.isSpecial = false,
    this.linkTarget,
    this.isBroken = false,
  });

  final String name;
  final String path;

  /// For a link: whether it points to a folder.
  final bool isDirectory;
  final bool isSymlink;
  final int? size;
  final DateTime? modified;

  /// Permission bits, with setuid, setgid and sticky.
  final int? mode;
  final String? owner;
  final String? group;

  /// Numeric owner and group, where the server gives them.
  final int? uid;
  final int? gid;

  /// A device, pipe or socket: nothing to read or preview.
  final bool isSpecial;

  /// Where a link points, as written in it, once known.
  final String? linkTarget;

  /// A link to something that is not there.
  final bool isBroken;

  bool get isHidden => name.startsWith('.');

  FileEntry withLink({required String? target, required bool broken}) => FileEntry(
    name: name,
    path: path,
    isDirectory: isDirectory,
    isSymlink: isSymlink,
    size: size,
    modified: modified,
    mode: mode,
    owner: owner,
    group: group,
    uid: uid,
    gid: gid,
    isSpecial: isSpecial,
    linkTarget: target,
    isBroken: broken,
  );
}

/// What a file pane can browse.
abstract interface class FileSource {
  bool get isRemote;
  p.Context get pathContext;

  /// The folder the pane starts in.
  Future<String> home();

  /// The user's own folder, which `~` stands for in a typed path.
  Future<String> userHome();

  /// The folder the user may not go above, or null when anything is allowed.
  String? get root;

  /// False when changing permissions makes no sense here.
  bool get hasPermissions;

  /// Whether owner and group can be changed here, by number.
  bool get hasOwners;
  Future<List<FileEntry>> list(String dir);

  /// [links] with their targets, where [list] left them out because each
  /// takes a round trip.
  Future<List<FileEntry>> describeLinks(List<FileEntry> links);

  /// What is at [path] now: for a link, what it points to, or with
  /// [followLinks] off the link itself.
  Future<FileEntry> stat(String path, {bool followLinks = true});
  Future<void> mkdir(String path);

  /// Creates an empty file; never touches one that is there.
  Future<void> createFile(String path);

  /// The first [limit] bytes of a file, links followed. Refuses folders,
  /// devices and pipes. A cancelled read ends after the megabyte it is at.
  Future<Uint8List> read(String path, {required int limit, SizeCancellation? cancel});
  Future<void> rename(String from, String to);
  Future<void> delete(FileEntry entry);

  /// Sets the permissions of what is at [path]; for a link, of its target.
  Future<void> chmod(String path, int mode);

  /// Sets the owner and group, by number, of what is at [path]; for a link,
  /// of its target. Both are always sent: servers take them as a pair.
  Future<void> chown(String path, int uid, int gid);
  Future<bool> exists(String path);

  /// Lists folders for an on-demand size calculation.
  SizeWalkSource get sizeWalker;

  /// Names this source in the size cache: the same folder on two servers
  /// must not share a cached size.
  String get cacheId;
}

/// The folder a typed path means: `~` is the user's home folder, and a path
/// that is not absolute starts in [dir], the folder on show.
Future<String> resolveTypedPath(FileSource source, String? dir, String typed) async {
  final ctx = source.pathContext;
  var path = typed.trim();
  if (path == '~' || path.startsWith('~/') || (!source.isRemote && path.startsWith('~${ctx.separator}'))) {
    path = ctx.join(await source.userHome(), path.length > 2 ? path.substring(2) : '');
  }
  return ctx.normalize(dir == null ? path : ctx.join(dir, path));
}

/// Refuses to read what is not a file: a pipe or device can block for good
/// or never end.
void _ensureReadable(FileEntry e) {
  if (e.isDirectory) throw AppException(FailureKind.validation, '${e.name} is a folder.');
  if (e.isSpecial) throw AppException(FailureKind.unsupported, '${e.name} is a device, pipe or socket, not a file.');
}

Future<Uint8List> _inParts(
  int limit,
  SizeCancellation? cancel,
  Future<Uint8List> Function(int offset, int length) read,
) async {
  final out = BytesBuilder(copy: false);
  while (out.length < limit) {
    if (cancel?.isCancelled ?? false) throw AppException(FailureKind.cancelled, 'Reading was cancelled.');
    final part = await read(out.length, min(1 << 20, limit - out.length));
    if (part.isEmpty) break;
    out.add(part);
  }
  return out.takeBytes();
}

class LocalFileSource implements FileSource {
  const LocalFileSource({this.startPath = ''});

  /// Where the pane opens; empty for the home folder. Ignored on Android,
  /// where only the app's own folder is shown. The home folder is used
  /// instead when it is missing or a network path.
  final String startPath;

  @override
  SizeWalkSource get sizeWalker => const LocalSizeWalkSource();

  @override
  String get cacheId => 'local';

  /// On Android the app only shows its own folder: the levels above hold the
  /// database and settings, and other folders are closed to apps.
  @override
  String? get root => PlatformInfo.isAndroid ? PlatformInfo.homeDirectory : null;

  @override
  bool get hasPermissions => !Platform.isWindows && !PlatformInfo.isAndroid;

  // Only an administrator may give files away, so it is not offered here.
  @override
  bool get hasOwners => false;

  @override
  bool get isRemote => false;

  @override
  p.Context get pathContext => p.context;

  @override
  Future<String> userHome() async => PlatformInfo.homeDirectory;

  @override
  Future<String> home() async {
    // A network path is never touched: on Windows, looking at one sends the
    // user's sign-in to that host.
    if (startPath.isEmpty || PlatformInfo.isAndroid || PathGuard.isNetworkPath(startPath)) {
      return PlatformInfo.homeDirectory;
    }
    final start = p.normalize(startPath);
    return await Directory(start).exists() ? start : PlatformInfo.homeDirectory;
  }

  @override
  Future<List<FileEntry>> list(String dir) async {
    final d = Directory(dir);
    if (!await d.exists()) throw AppException(FailureKind.notFound, 'Folder not found: $dir');
    final result = <FileEntry>[];
    try {
      await for (final e in d.list(followLinks: false)) {
        result.add(await _entry(e));
      }
    } on FileSystemException catch (e) {
      throw AppException.from(e, action: 'Listing $dir');
    }
    result.sort(_compare);
    return result;
  }

  static Future<FileEntry> _entry(FileSystemEntity e) async {
    final isLink = e is Link;
    final stat = await FileStat.stat(e.path);
    // FileStat does not throw for what is missing: it reports a size of -1
    // and a date in 1970. A device is reported the same way (many a service
    // is switched off with a link to /dev/null), but its path leads somewhere.
    final known = stat.type != FileSystemEntityType.notFound;
    final device = !known && await _leadsSomewhere(e.path);
    final isDir = stat.type == FileSystemEntityType.directory;
    String? target;
    if (isLink) {
      try {
        target = await e.target();
      } on FileSystemException {
        target = null;
      }
    }
    return FileEntry(
      name: p.basename(e.path),
      path: e.path,
      isDirectory: isDir,
      isSymlink: isLink,
      size: isDir || !known ? null : stat.size,
      modified: known ? stat.modified : null,
      mode: Platform.isWindows || !known ? null : stat.mode & 0xFFF,
      isSpecial: device || stat.type == FileSystemEntityType.pipe || stat.type == FileSystemEntityType.unixDomainSock,
      linkTarget: target,
      isBroken: isLink && !known && !device,
    );
  }

  static Future<bool> _leadsSomewhere(String path) async {
    try {
      await File(path).resolveSymbolicLinks();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  @override
  Future<List<FileEntry>> describeLinks(List<FileEntry> links) async => links;

  @override
  Future<FileEntry> stat(String path, {bool followLinks = true}) => _wrap('Opening $path', () async {
    final type = await FileSystemEntity.type(path, followLinks: followLinks);
    if (type == FileSystemEntityType.notFound && !await _leadsSomewhere(path)) {
      throw AppException(FailureKind.notFound, 'Not found: $path');
    }
    return _entry(type == FileSystemEntityType.link ? Link(path) : File(path));
  });

  @override
  Future<void> mkdir(String path) => _wrap('Creating folder', () => Directory(path).create());

  @override
  Future<void> createFile(String path) => _wrap('Creating ${p.basename(path)}', () async {
    if (await exists(path)) throw _taken(p.basename(path));
    await File(path).create(exclusive: true);
  });

  @override
  Future<Uint8List> read(String path, {required int limit, SizeCancellation? cancel}) =>
      _wrap('Reading ${p.basename(path)}', () async {
        _ensureReadable(await stat(path));
        final file = await File(path).open();
        try {
          return await _inParts(limit, cancel, (_, n) => file.read(n));
        } finally {
          await file.close();
        }
      });

  @override
  Future<void> rename(String from, String to) async {
    if (!await exists(to)) return _move(from, to);
    // Where the file system ignores letter case (Windows and macOS by
    // default), "README.md" is found when "readme.md" is there: then it is
    // the item being renamed, and only its spelling changes.
    if (!await _isRespelling(from, to)) {
      throw _taken(p.basename(to));
    }
    // By way of a free name, so that no system takes the target for
    // another item to replace.
    final temp = p.join(p.dirname(from), '.${p.basename(from)}.renaming-${DateTime.now().microsecondsSinceEpoch}');
    if (await exists(temp)) throw AppException(FailureKind.storage, 'Could not rename ${p.basename(from)}; try again.');
    await _move(from, temp);
    try {
      await _move(temp, to);
    } on Object {
      // Back to the old name; the first error is the one to report.
      try {
        await _move(temp, from);
      } on Object {
        // Left under the temporary name, next to where it was.
      }
      rethrow;
    }
  }

  /// Whether [to] is the item at [from] under another spelling: the same
  /// item, while no entry in its folder is spelled exactly as [to]. Two
  /// hard links are the same file too, but each is an entry of its own.
  Future<bool> _isRespelling(String from, String to) async {
    try {
      if (!await sameEntry(from, to)) return false;
      final name = p.basename(to);
      return !await Directory(p.dirname(to)).list().any((e) => p.basename(e.path) == name);
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _move(String from, String to) async {
    final type = await FileSystemEntity.type(from, followLinks: false);
    await _wrap(
      'Renaming',
      () => switch (type) {
        FileSystemEntityType.directory => Directory(from).rename(to),
        FileSystemEntityType.link => Link(from).rename(to),
        _ => File(from).rename(to),
      },
    );
  }

  @override
  Future<void> delete(FileEntry entry) => _wrap('Deleting ${entry.name}', () async {
    if (entry.isSymlink) {
      await Link(entry.path).delete();
    } else if (entry.isDirectory) {
      await Directory(entry.path).delete(recursive: true);
    } else {
      await File(entry.path).delete();
    }
  });

  @override
  Future<void> chmod(String path, int mode) async {
    if (Platform.isWindows) throw AppException(FailureKind.unsupported, 'Permissions are not supported on Windows.');
    // Five digits: with fewer, GNU chmod leaves a folder's setuid and setgid
    // bits on although the mode does not have them.
    final r = await Process.run('chmod', [(mode & 0xFFF).toRadixString(8).padLeft(5, '0'), path]);
    if (r.exitCode != 0) throw AppException(FailureKind.storage, 'chmod failed: ${r.stderr}'.trim());
  }

  @override
  Future<void> chown(String path, int uid, int gid) async =>
      throw AppException(FailureKind.unsupported, 'The owner of files on this computer is not changed here.');

  @override
  Future<bool> exists(String path) async =>
      await FileSystemEntity.type(path, followLinks: false) != FileSystemEntityType.notFound;

  /// Whether [a] and [b] name the same item, links not followed.
  @protected
  @visibleForTesting
  Future<bool> sameEntry(String a, String b) => FileSystemEntity.identical(a, b);
}

class RemoteFileSource implements FileSource {
  RemoteFileSource(this.fs, {this.cacheId = 'remote', this.startPath = ''});
  final RemoteFs fs;

  /// Where the pane opens; empty for the login folder. `~/x` is taken from
  /// the login folder.
  final String startPath;

  @override
  final String cacheId;

  @override
  SizeWalkSource get sizeWalker => SftpSizeWalkSource(fs.client);

  @override
  String? get root => null;

  @override
  bool get hasPermissions => true;

  @override
  bool get hasOwners => true;

  @override
  bool get isRemote => true;

  @override
  p.Context get pathContext => posix;

  @override
  Future<String> userHome() => fs.home();

  @override
  Future<String> home() async {
    final start = startPath.trim();
    if (start.isEmpty) return fs.home();
    if (start == '~' || start.startsWith('~/')) {
      final home = await fs.home();
      return start == '~' ? home : posix.join(home, start.substring(2));
    }
    return fs.canonical(start);
  }

  @override
  Future<List<FileEntry>> list(String dir) async {
    final entries = await fs.list(dir);
    return [
      for (final e in entries)
        FileEntry(
          name: e.name,
          path: e.path,
          isDirectory: e.isDirectory,
          isSymlink: e.isSymlink,
          size: e.isDirectory ? null : e.size,
          modified: e.modified,
          mode: e.mode == null ? null : e.mode! & 0xFFF,
          owner: e.owner ?? e.uid?.toString(),
          group: e.group ?? e.gid?.toString(),
          uid: e.uid,
          gid: e.gid,
          isSpecial: e.mode != null && _isSpecial(SftpFileMode.value(e.mode!).type),
        ),
    ];
  }

  static bool _isSpecial(SftpFileType type) => switch (type) {
    SftpFileType.blockDevice || SftpFileType.characterDevice || SftpFileType.pipe || SftpFileType.socket => true,
    _ => false,
  };

  @override
  Future<List<FileEntry>> describeLinks(List<FileEntry> links) => inBatches(links, (e) async {
    final (target, broken) = await (_linkTarget(e.path), _isBroken(e)).wait;
    return e.withLink(target: target, broken: broken);
  });

  Future<String?> _linkTarget(String path) async {
    try {
      return await fs.client.readlink(path);
    } on Object {
      return null; // A detail: the link still works without it.
    }
  }

  Future<bool> _isBroken(FileEntry e) async {
    if (e.isDirectory) return false;
    try {
      await fs.client.stat(e.path);
      return false;
    } on SftpStatusError catch (err) {
      return err.code == SftpStatusCode.noSuchFile;
    } on Object {
      return false;
    }
  }

  @override
  Future<FileEntry> stat(String path, {bool followLinks = true}) => _wrap('Opening $path', () async {
    final a = await fs.client.stat(path, followLink: followLinks);
    final time = a.modifyTime;
    return FileEntry(
      name: posix.basename(path),
      path: path,
      isDirectory: a.isDirectory,
      isSymlink: a.isSymbolicLink,
      size: a.isDirectory ? null : a.size,
      modified: time == null ? null : DateTime.fromMillisecondsSinceEpoch(time * 1000),
      mode: a.mode == null ? null : a.mode!.value & 0xFFF,
      owner: a.userID?.toString(),
      group: a.groupID?.toString(),
      uid: a.userID,
      gid: a.groupID,
      isSpecial: a.type != null && _isSpecial(a.type!),
    );
  });

  @override
  Future<void> mkdir(String path) => fs.mkdir(path);

  @override
  Future<void> createFile(String path) => _wrap('Creating ${posix.basename(path)}', () async {
    // Servers answer only "Failure" for a name that is taken, so it is
    // looked at first; "exclusive" is what keeps a file made meanwhile.
    if (await exists(path)) throw _taken(posix.basename(path));
    final file = await fs.client.open(
      path,
      mode: SftpFileOpenMode.create | SftpFileOpenMode.write | SftpFileOpenMode.exclusive,
    );
    await file.close();
  });

  @override
  Future<Uint8List> read(String path, {required int limit, SizeCancellation? cancel}) =>
      _wrap('Reading ${posix.basename(path)}', () async {
        _ensureReadable(await stat(path));
        final file = await fs.client.open(path);
        try {
          return await _inParts(limit, cancel, (at, n) => file.readBytes(offset: at, length: n));
        } finally {
          await file.close();
        }
      });

  @override
  Future<void> rename(String from, String to) async {
    // The server would replace what is at [to] without asking.
    if (await exists(to) && !await _isRespelling(from, to)) throw _taken(posix.basename(to));
    await fs.rename(from, to);
  }

  /// Whether [to] is [from] in other letter case on a server that ignores
  /// case (macOS, Windows): found when asked for, yet no entry in the folder
  /// is spelled that way.
  Future<bool> _isRespelling(String from, String to) async {
    if (from == to || from.toLowerCase() != to.toLowerCase() || posix.dirname(from) != posix.dirname(to)) return false;
    final names = {for (final n in await fs.client.listdir(posix.dirname(to))) n.filename};
    return names.contains(posix.basename(from)) && !names.contains(posix.basename(to));
  }

  @override
  Future<void> delete(FileEntry entry) async {
    await fs.delete(
      RemoteEntry(name: entry.name, path: entry.path, isDirectory: entry.isDirectory, isSymlink: entry.isSymlink),
    );
  }

  @override
  Future<void> chmod(String path, int mode) => fs.chmod(path, mode);

  @override
  Future<void> chown(String path, int uid, int gid) =>
      _wrap('Changing the owner', () => fs.client.setStat(path, SftpFileAttrs(userID: uid, groupID: gid)));

  /// A link counts as itself, whatever it points to: writing over one that
  /// points nowhere would still replace it.
  @override
  Future<bool> exists(String path) => _wrap('Checking $path', () async {
    try {
      await fs.client.stat(path, followLink: false);
      return true;
    } on SftpStatusError catch (e) {
      if (e.code == SftpStatusCode.noSuchFile) return false;
      rethrow;
    }
  });
}

AppException _taken(String name) => AppException(FailureKind.validation, '$name already exists.');

Future<T> _wrap<T>(String action, Future<T> Function() body) async {
  try {
    return await body();
  } on Object catch (e) {
    throw AppException.from(e, action: action);
  }
}

int _compare(FileEntry a, FileEntry b) {
  if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
  return a.name.toLowerCase().compareTo(b.name.toLowerCase());
}
