import 'package:dartssh2/dartssh2.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../../core/errors/app_exception.dart';
import '../../core/logging/app_logger.dart';
import '../../core/utilities/batches.dart';
import '../ssh/ssh_connection.dart';

final posix = p.posix;
final _log = Logger('sftp.fs');

/// A remote directory entry, normalised for the UI.
class RemoteEntry {
  const RemoteEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    required this.isSymlink,
    this.size,
    this.modified,
    this.mode,
    this.uid,
    this.gid,
    this.owner,
    this.group,
  });

  final String name;
  final String path;
  final bool isDirectory;
  final bool isSymlink;
  final int? size;
  final DateTime? modified;
  final int? mode;
  final int? uid;
  final int? gid;

  /// Parsed from the server's `ls -l` style long name when available.
  final String? owner;
  final String? group;
}

/// File operations over an [SftpClient] with consistent error mapping.
class RemoteFs {
  RemoteFs(this._client) : _connection = null;

  /// Over [connection], whose file server is started again should it end
  /// while the connection lives on (an idle limit, or an administrator).
  RemoteFs.over(SshConnection connection, this._client) : _connection = connection;

  SftpClient _client;
  final SshConnection? _connection;

  SftpClient get client => _client;

  /// Runs [request], and again on a new channel if the old one turns out to
  /// have ended. One that is not [repeatable] is not sent twice, as it may
  /// have been carried out; the next request then works.
  Future<T> _send<T>(Future<T> Function(SftpClient client) request, {bool repeatable = true}) async {
    final used = _client;
    try {
      return await request(used);
    } on SftpAbortError {
      final connection = _connection;
      if (connection == null || !connection.isConnected || connection.closedByUser) rethrow;
      connection.forgetSftp(used);
      _client = await connection.sftp();
      if (!repeatable) rethrow;
      return request(_client);
    }
  }

  Future<String> home() async {
    try {
      return await _send((c) => c.absolute('.'));
    } on Object catch (e) {
      throw AppException.from(e, action: 'Resolving home directory');
    }
  }

  Future<String> canonical(String path) async {
    try {
      return await _send((c) => c.absolute(path));
    } on Object catch (e) {
      throw AppException.from(e, action: 'Opening $path');
    }
  }

  Future<List<RemoteEntry>> list(String dir) async {
    try {
      final names = <SftpName>[];
      for (final n in await _send((c) => c.listdir(dir))) {
        if (n.filename == '.' || n.filename == '..') continue;
        // An SFTP file name never contains "/" or NUL. A server that sends
        // one is broken or hostile; the entry is left out rather than joined
        // into a path that points somewhere else.
        if (n.filename.isEmpty || n.filename.contains('/') || n.filename.contains('\u0000')) {
          _log.warn('Ignored an invalid file name in a listing', context: {'dir': dir});
          continue;
        }
        names.add(n);
      }
      final linkToDir = await _linksToFolders([
        for (final n in names)
          if (n.attr.isSymbolicLink) posix.join(dir, n.filename),
      ]);
      final entries = <RemoteEntry>[];
      for (final n in names) {
        final path = posix.join(dir, n.filename);
        final isLink = n.attr.isSymbolicLink;
        final isDir = isLink ? linkToDir[path]! : n.attr.isDirectory;
        final (owner, group) = _ownerFromLongname(n.longname);
        entries.add(
          RemoteEntry(
            name: n.filename,
            path: path,
            isDirectory: isDir,
            isSymlink: isLink,
            size: n.attr.size,
            modified: n.attr.modifyTime == null ? null : DateTime.fromMillisecondsSinceEpoch(n.attr.modifyTime! * 1000),
            mode: n.attr.mode?.value,
            uid: n.attr.userID,
            gid: n.attr.groupID,
            owner: owner,
            group: group,
          ),
        );
      }
      entries.sort((a, b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
      return entries;
    } on Object catch (e) {
      throw AppException.from(e, action: 'Listing $dir');
    }
  }

  /// Whether each link points to a folder; a dangling one does not. Each
  /// takes a round trip, so they are asked together: a folder full of links
  /// (as /usr/lib often is) opens in about the time of one, not hundreds.
  Future<Map<String, bool>> _linksToFolders(List<String> links) async {
    final dirs = await inBatches(links, (path) async {
      try {
        return (await _send((c) => c.stat(path))).isDirectory;
      } on Object {
        return false; // dangling link
      }
    });
    return {for (var i = 0; i < links.length; i++) links[i]: dirs[i]};
  }

  static final _blanks = RegExp(r'\s+');
  static final _modeColumn = RegExp(r'^[dlcbps-][rwxsStT-]{9}');

  static (String?, String?) _ownerFromLongname(String longname) {
    // e.g. "-rw-r--r--    1 alice    staff        1234 Jan  1 12:00 file"
    final parts = longname.trim().split(_blanks);
    if (parts.length >= 4 && _modeColumn.hasMatch(parts[0])) {
      return (parts[2], parts[3]);
    }
    return (null, null);
  }

  Future<SftpFileAttrs?> statOrNull(String path) async {
    try {
      return await _send((c) => c.stat(path));
    } on SftpStatusError catch (e) {
      if (e.code == SftpStatusCode.noSuchFile) return null;
      throw AppException.from(e, action: 'Checking $path');
    }
  }

  Future<void> mkdir(String path) => _wrap('Creating folder $path', (c) => c.mkdir(path));

  Future<void> mkdirs(String path) async {
    final parts = posix.split(path);
    var current = '';
    for (final part in parts) {
      current = current.isEmpty ? part : posix.join(current, part);
      final st = await statOrNull(current);
      if (st == null) {
        await mkdir(current);
      } else if (!st.isDirectory) {
        throw AppException(FailureKind.sftp, '$current exists and is not a folder.');
      }
    }
  }

  /// Makes a folder that only the user may open.
  Future<void> mkdirPrivate(String path) =>
      _wrap('Creating folder $path', (c) => c.mkdir(path, SftpFileAttrs(mode: const SftpFileMode.value(0x1C0))));

  /// Deletes a folder with nothing in it; refused by the server otherwise.
  Future<void> removeEmptyFolder(String path) => _wrap('Deleting $path', (c) => c.rmdir(path));

  Future<void> rename(String from, String to) => _wrap('Renaming', (c) => c.rename(from, to));

  Future<void> chmod(String path, int mode) =>
      _wrap('Changing permissions', (c) => c.setStat(path, SftpFileAttrs(mode: SftpFileMode.value(mode & 0xFFF))));

  /// Deletes a file, or a folder recursively.
  Future<void> delete(RemoteEntry entry) async {
    if (entry.isDirectory && !entry.isSymlink) {
      for (final child in await list(entry.path)) {
        await delete(child);
      }
      await _wrap('Deleting ${entry.path}', (c) => c.rmdir(entry.path));
    } else {
      await _wrap('Deleting ${entry.path}', (c) => c.remove(entry.path));
    }
  }

  Future<T> _wrap<T>(String action, Future<T> Function(SftpClient client) body) async {
    try {
      return await _send(body, repeatable: false);
    } on Object catch (e) {
      throw AppException.from(e, action: action);
    }
  }
}

/// Whether [link], at [path] on a server, is somebody else's in a folder
/// everyone may write to, such as /tmp: perhaps a trap that leads a write to
/// a file of the user. Linux does not follow such a link either, but would
/// not notice where the path it leads to is used.
Future<bool> remoteLinkIsForeign(
  String path,
  SftpFileAttrs link,
  Future<SftpFileAttrs> Function(String path) stat,
) async {
  final dir = await stat(posix.dirname(path));
  if ((dir.mode?.value ?? 0) & 0x2 == 0 || link.userID == null || link.userID == dir.userID) return false;
  // The folder a session begins in is the user's own.
  return link.userID != (await stat('.')).userID;
}
