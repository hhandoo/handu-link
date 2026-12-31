import 'dart:io';

import 'package:path/path.dart' as p;

import '../../core/errors/app_exception.dart';
import '../../core/security/path_guard.dart';
import '../../core/utilities/format.dart';
import '../../domain/entities/transfer.dart';
import '../ssh/ssh_connection.dart';
import 'file_source.dart';
import 'folder_walk.dart';
import 'transfer_checksum.dart';
import 'transfer_partial.dart';

/// How a file or folder differs between the two sides.
enum DifferenceKind {
  onlyHere('Only here'),
  onlyServer('Only on server'),
  newerHere('Newer here'),
  newerServer('Newer on server'),
  otherTime('Same size, different time'),

  /// Of the same time, so neither is known to be the newer one.
  otherSize('Different size'),

  /// Alike in size and time; the checksums told them apart.
  otherContent('Different contents'),

  /// A file on one side and a folder on the other.
  otherKind('File and folder');

  const DifferenceKind(this.label);
  final String label;
}

/// A file or folder on one side, as it was when it was listed.
class SideEntry {
  const SideEntry({required this.isDirectory, this.size = 0, this.modified});
  final bool isDirectory;
  final int size;

  /// Seconds since the epoch, as SFTP has them; null when not known.
  final int? modified;

  TransferExpectation get expectation => TransferExpectation.file(size: size, modified: modified);
  DateTime? get time => modified == null ? null : DateTime.fromMillisecondsSinceEpoch(modified! * 1000);
}

class FolderDifference {
  const FolderDifference({required this.path, required this.kind, this.here, this.there});

  /// Relative to both folders, `/` between names.
  final String path;
  final DifferenceKind kind;

  /// On this computer, and on the server; null where it is missing.
  final SideEntry? here;
  final SideEntry? there;

  /// A folder on the side that has it.
  bool get isDirectory => (here ?? there)!.isDirectory;

  /// Positive when the one here is newer, negative when the one on the
  /// server is, 0 when that cannot be told.
  int get newer {
    final mine = here?.modified, theirs = there?.modified;
    if (mine == null || theirs == null || (mine - theirs).abs() <= FolderComparison.timeTolerance) return 0;
    return mine - theirs;
  }
}

/// Something that takes no part in the comparison, and why.
typedef LeftOut = ({String path, bool onServer, String reason});

/// What came of comparing contents by checksum.
class ContentCheck {
  const ContentCheck({required this.same, required this.different, required this.unavailable, this.reason});
  final int same;
  final int different;

  /// Files compared by size and time only, as there was no checksum.
  final int unavailable;
  final String? reason;
}

/// Two folders compared, by the metadata of what is in them.
class FolderComparison {
  const FolderComparison({
    required this.localRoot,
    required this.remoteRoot,
    required this.differences,
    required this.same,
    required this.leftOut,
    required this.unreadableHere,
    required this.unreadableServer,
    this.content,
  });

  /// SFTP has whole seconds and some file systems every second one, so times
  /// this close, in seconds, count as equal.
  static const timeTolerance = 2;

  final String localRoot;
  final String remoteRoot;

  /// A folder comes right before what is in it.
  final List<FolderDifference> differences;

  /// Files of the same size and time, by relative path.
  final Map<String, ({SideEntry here, SideEntry there})> same;

  /// Links, special files and names that cannot be used on both sides, with
  /// everything below them.
  final List<LeftOut> leftOut;

  /// Folders that could not be listed; nothing is known about what is in
  /// them, so neither side's contents are compared.
  final List<String> unreadableHere;
  final List<String> unreadableServer;

  final ContentCheck? content;

  /// Both sides were read to the last folder.
  bool get isComplete => unreadableHere.isEmpty && unreadableServer.isEmpty;

  /// The full path of [path] on this computer. Names from the server were
  /// checked when they were compared, and are again.
  String localPath(String path) =>
      path.split('/').fold(localRoot, (dir, name) => PathGuard.child(dir, name, context: p.context));

  String remotePath(String path) => p.posix.joinAll([remoteRoot, ...path.split('/')]);
}

/// How far a comparison has got.
typedef CompareProgress = ({int here, int server});

/// The most entries of one side that are compared.
const maxComparedEntries = 100000;

/// Compares everything below [localRoot] with everything below [remoteRoot]:
/// one listing for each folder, no file opened and no link followed. Returns
/// null when [cancellation] stopped it; throws when either folder cannot be
/// read at all or holds more than [maxEntries].
///
/// With [ignoreCase], as on Windows and macOS, names that differ only in
/// letter case cannot both be saved here; they are left out and reported.
Future<FolderComparison?> compareFolders({
  required FileSource local,
  required String localRoot,
  required FileSource remote,
  required String remoteRoot,
  required SizeCancellation cancellation,
  bool? ignoreCase,
  int maxEntries = maxComparedEntries,
  void Function(CompareProgress progress)? onProgress,
}) async {
  final here = _Side(local, localRoot, cancellation, maxEntries);
  final server = _Side(remote, remoteRoot, cancellation, maxEntries);
  void report() => onProgress?.call((here: here.entries.length, server: server.entries.length));
  // The other side need not go on once one has failed.
  Future<void> walk(_Side side, _Side other) async {
    await side.walk(report);
    if (side.rootError != null || side.isFull) other.cancel();
  }

  await Future.wait([walk(here, server), walk(server, here)]);
  if (cancellation.isCancelled) return null;
  for (final side in [here, server]) {
    final where = identical(side, here) ? 'on this computer' : 'on the server';
    if (side.rootError case final error?) {
      throw AppException.from(error, action: 'Reading the folder $where');
    }
    if (side.isFull) {
      throw AppException(
        FailureKind.validation,
        'The folder $where holds more than ${formatCount(maxEntries)} items.',
        hint: 'Compare smaller folders one at a time.',
      );
    }
  }
  return _Comparer(here, server, ignoreCase: ignoreCase ?? await ignoresCase(localRoot, here.entries.keys)).compare();
}

/// Whether the file system of the folder [dir] takes "A" and "a" for the same
/// name. Elsewhere than on Windows and macOS that can differ from folder to
/// folder (a memory card, the shared storage of Android), so one of the
/// [names] in it is asked for in other letter case; with none to ask for,
/// [dir] itself is.
Future<bool> ignoresCase(
  String dir,
  Iterable<String> names, {
  Future<bool> Function(String a, String b) identical = FileSystemEntity.identical,
}) async {
  if (Platform.isWindows || Platform.isMacOS) return true;
  String other(String name) => name.toUpperCase() == name ? name.toLowerCase() : name.toUpperCase();
  final inside = names.where((n) => !n.contains('/') && other(n) != n).firstOrNull;
  final (folder, name) = inside == null ? (p.dirname(dir), p.basename(dir)) : (dir, inside);
  if (other(name) == name) return false;
  try {
    return await identical(p.join(folder, name), p.join(folder, other(name)));
  } on FileSystemException {
    return false;
  }
}

/// One side as it is being listed.
class _Side extends SizeCancellation {
  _Side(this.source, this.root, this._parent, this.maxEntries);
  final FileSource source;
  final String root;
  final SizeCancellation _parent;
  final int maxEntries;

  /// By relative path; each folder before what is in it.
  final entries = <String, SizeWalkEntry>{};
  final unreadable = <String>[];
  Object? rootError;
  bool isFull = false;

  @override
  bool get isCancelled => super.isCancelled || _parent.isCancelled;

  Future<void> walk(void Function() onFolderDone) async {
    final walker = source.sizeWalker;
    final folders = {root: ''};
    final failed = <String>[];
    final result = await FolderWalk(source: walker).run(
      root,
      cancellation: this,
      unreadable: failed,
      onEntry: (dir, e) {
        if (entries.length >= maxEntries) {
          isFull = true;
          return cancel();
        }
        final parent = folders[dir]!;
        final path = parent.isEmpty ? e.name : '$parent/${e.name}';
        entries[path] = e;
        if (e.kind == SizeWalkKind.directory) folders[walker.join(dir, e.name)] = path;
      },
      onFolderDone: onFolderDone,
    );
    rootError = result.rootError;
    final ctx = source.pathContext;
    unreadable.addAll([for (final f in failed) folders[f] ?? ctx.split(ctx.relative(f, from: root)).join('/')]);
  }
}

/// [paths] with each folder right before what is in it: "a", "a/b", "a.txt".
List<String> _inTreeOrder(Iterable<String> paths) {
  final sorted = [for (final path in paths) path.replaceAll('/', '\u0000')]..sort();
  return [for (final path in sorted) path.replaceAll('\u0000', '/')];
}

class _Comparer {
  _Comparer(this.here, this.server, {required this.ignoreCase});
  final _Side here;
  final _Side server;
  final bool ignoreCase;

  final _leftOut = <LeftOut>[];

  /// Keys of what takes no part, and with it everything below.
  final _closed = <String>{};

  String _key(String path) => ignoreCase ? path.toLowerCase() : path;

  static String _parent(String path) => path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '';

  /// Whether something above [key] is closed. Asked for folders first, so
  /// closing each one below keeps this a single step.
  bool _isClosedAbove(String key) => _closed.contains(_parent(key));

  static String? _refusal(SizeWalkEntry e, {required bool onServer}) {
    if (TransferPartial.isPartial(e.name)) return 'it belongs to an unfinished transfer';
    if (e.name.contains('\uFFFD')) return 'its name is not valid UTF-8';
    final name = PathGuard.entryNameError(e.name);
    if (name != null) return name;
    return switch (e.kind) {
      SizeWalkKind.file when !onServer && e.modified == null => 'it could not be looked at',
      SizeWalkKind.symlink => 'it is a link',
      SizeWalkKind.other => 'it is not a regular file',
      SizeWalkKind.file || SizeWalkKind.directory => null,
    };
  }

  FolderComparison compare() {
    final spelled = <String, Set<String>>{};
    for (final path in here.entries.keys.followedBy(server.entries.keys)) {
      spelled.putIfAbsent(_key(path), () => {}).add(path);
    }
    final keys = _inTreeOrder(spelled.keys);
    final unreadable = {...here.unreadable.map(_key), ...server.unreadable.map(_key)};
    final differences = <FolderDifference>[];
    final same = <String, ({SideEntry here, SideEntry there})>{};
    for (final key in keys) {
      if (_isClosedAbove(key)) {
        _closed.add(key);
        continue;
      }
      final paths = spelled[key]!;
      if (paths.length > 1) {
        _closed.add(key);
        for (final path in paths) {
          _leftOut.add((
            path: path,
            onServer: server.entries.containsKey(path),
            reason: 'another name differs only in letter case, and this computer cannot tell them apart',
          ));
        }
        continue;
      }
      final path = paths.single;
      final mine = here.entries[path], theirs = server.entries[path];
      var refused = false;
      for (final (e, onServer) in [(mine, false), (theirs, true)]) {
        final reason = e == null ? null : _refusal(e, onServer: onServer);
        if (reason == null) continue;
        _leftOut.add((path: path, onServer: onServer, reason: reason));
        refused = true;
      }
      if (refused) {
        _closed.add(key);
        continue;
      }
      // What is in it is not known on that side, so it cannot be said to be
      // missing there.
      if (unreadable.contains(key)) _closed.add(key);
      final difference = _difference(path, _entry(mine), _entry(theirs));
      if (difference == null) {
        if (!mine!.isFolder) same[path] = (here: _entry(mine)!, there: _entry(theirs)!);
        continue;
      }
      if (difference.kind == DifferenceKind.otherKind) _closed.add(key);
      differences.add(difference);
    }
    return FolderComparison(
      localRoot: here.root,
      remoteRoot: server.root,
      differences: differences,
      same: same,
      leftOut: _leftOut,
      unreadableHere: here.unreadable,
      unreadableServer: server.unreadable,
    );
  }

  static SideEntry? _entry(SizeWalkEntry? e) => e == null
      ? null
      : SideEntry(
          isDirectory: e.isFolder,
          size: e.isFolder ? 0 : e.size,
          modified: e.modified == null ? null : epochSeconds(e.modified!),
        );

  static FolderDifference? _difference(String path, SideEntry? mine, SideEntry? theirs) {
    FolderDifference of(DifferenceKind kind) => FolderDifference(path: path, kind: kind, here: mine, there: theirs);
    if (mine == null) return of(DifferenceKind.onlyServer);
    if (theirs == null) return of(DifferenceKind.onlyHere);
    if (mine.isDirectory != theirs.isDirectory) return of(DifferenceKind.otherKind);
    if (mine.isDirectory) return null;
    final timed = mine.modified != null && theirs.modified != null;
    final newer = of(DifferenceKind.otherSize).newer;
    if (mine.size == theirs.size) return timed && newer == 0 ? null : of(DifferenceKind.otherTime);
    if (newer == 0) return of(DifferenceKind.otherSize);
    return of(newer > 0 ? DifferenceKind.newerHere : DifferenceKind.newerServer);
  }
}

extension on SizeWalkEntry {
  bool get isFolder => kind == SizeWalkKind.directory;
}

/// Compares the SHA-256 of the files that look the same. Those that turn out
/// to differ join the differences; those without a checksum stay as they are
/// and are counted. Returns null when [cancellation] stopped it.
///
/// The server computes its own with a command, so nothing is downloaded, and
/// nothing can be told where [mayRunCommands] is false or it has no tool.
Future<FolderComparison?> compareContents(
  FolderComparison comparison, {
  required SshConnection connection,
  required bool mayRunCommands,
  required SizeCancellation cancellation,
  void Function(int done, int total)? onProgress,
}) async {
  final paths = comparison.same.keys.toList();
  final different = <String>{};
  var same = 0, failed = 0, refused = 0, next = 0;
  // A server without a tool for it says so each time; a few answers are enough.
  bool hopeless() => !connection.isConnected || (refused >= 3 && same + different.length == 0);

  Future<void> lane() async {
    while (next < paths.length && !cancellation.isCancelled && !hopeless()) {
      final path = paths[next++];
      final size = comparison.same[path]!.here.size;
      // As for a finished transfer: 5 MB/s at worst.
      final timeout = Duration(seconds: 60 + size ~/ (5 << 20));
      final theirs = TransferChecksum.remote(connection, comparison.remotePath(path), timeout: timeout);
      String? mine;
      try {
        mine = await TransferChecksum.local(comparison.localPath(path));
      } on FileSystemException {
        mine = null;
      }
      final sum = await theirs;
      if (sum == null) refused++;
      if (sum == null || mine == null) {
        failed++;
      } else if (sum == mine) {
        same++;
      } else {
        different.add(path);
      }
      onProgress?.call(same + different.length + failed, paths.length);
    }
  }

  if (mayRunCommands) await Future.wait([for (var i = 0; i < 4; i++) lane()]);
  if (cancellation.isCancelled) return null;
  final unavailable = paths.length - same - different.length;
  final all = {
    for (final d in comparison.differences) d.path: d,
    for (final path in different)
      path: FolderDifference(
        path: path,
        kind: DifferenceKind.otherContent,
        here: comparison.same[path]!.here,
        there: comparison.same[path]!.there,
      ),
  };
  return FolderComparison(
    localRoot: comparison.localRoot,
    remoteRoot: comparison.remoteRoot,
    differences: [for (final path in _inTreeOrder(all.keys)) all[path]!],
    same: {
      for (final MapEntry(:key, :value) in comparison.same.entries)
        if (!different.contains(key)) key: value,
    },
    leftOut: comparison.leftOut,
    unreadableHere: comparison.unreadableHere,
    unreadableServer: comparison.unreadableServer,
    content: ContentCheck(
      same: same,
      different: different.length,
      unavailable: unavailable,
      reason: unavailable == 0
          ? null
          : !mayRunCommands
          ? 'running commands on this server is turned off in its connection settings'
          : !connection.isConnected
          ? 'the connection was lost'
          : hopeless()
          ? 'the server could not compute checksums'
          : 'the checksum could not be computed on one of the sides',
    ),
  );
}
