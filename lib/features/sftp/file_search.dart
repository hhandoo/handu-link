import '../../core/errors/app_exception.dart';
import 'folder_walk.dart';

/// Something found by [searchFolder].
class FileSearchHit {
  const FileSearchHit({required this.dir, required this.path, required this.entry});

  /// The folder it is in.
  final String dir;
  final String path;
  final SizeWalkEntry entry;
}

/// How a search went, or how far it has got while [running].
class FileSearchResult {
  const FileSearchResult({
    required this.running,
    required this.folders,
    required this.unreadable,
    this.limited = false,
    this.error,
  });

  final bool running;

  /// Folders looked into so far.
  final int folders;

  /// Folders that could not be read, so may hold more.
  final List<String> unreadable;

  /// Stopped at the most results it lists.
  final bool limited;

  /// Why the folder itself could not be searched.
  final String? error;
}

/// Whether a file name matches what the user typed: part of the name, or
/// all of it when `*` or `?` is used. Letter case does not count.
bool Function(String name) nameMatcher(String query) {
  final q = query.trim().toLowerCase();
  if (!q.contains('*') && !q.contains('?')) return (name) => name.toLowerCase().contains(q);
  final pattern = RegExp(
    // A run of stars means no more than one, and would take far longer.
    '^${q.replaceAll(RegExp(r'\*+'), '*').split('').map((c) => switch (c) {
      '*' => '.*',
      '?' => '.',
      _ => RegExp.escape(c),
    }).join()}\$',
    dotAll: true,
  );
  return (name) => pattern.hasMatch(name.toLowerCase());
}

/// Looks for files and folders named like [query] in [root] and everything
/// below it. It lists folders and nothing else, so it works for accounts
/// that may only use SFTP. Links are matched by name and not followed.
///
/// Hits are added to [hits], [maxHits] at most; [onProgress] is called now
/// and then while it runs. [cancellation] stops it.
Future<FileSearchResult> searchFolder(
  SizeWalkSource source,
  String root,
  String query, {
  required List<FileSearchHit> hits,
  required SizeCancellation cancellation,
  int maxHits = 1000,
  Duration progressInterval = const Duration(milliseconds: 120),
  void Function(FileSearchResult progress)? onProgress,
}) async {
  final matches = nameMatcher(query);
  final unreadable = <String>[];
  final watch = Stopwatch()..start();
  var last = Duration.zero;
  var folders = 0;
  var limited = false;
  final walk = await FolderWalk(source: source).run(
    root,
    cancellation: cancellation,
    unreadable: unreadable,
    onEntry: (dir, e) {
      if (!matches(e.name)) return;
      if (hits.length >= maxHits) {
        limited = true;
        cancellation.cancel();
        return;
      }
      hits.add(FileSearchHit(dir: dir, path: source.join(dir, e.name), entry: e));
    },
    onFolderDone: () {
      folders++;
      if (onProgress == null || watch.elapsed - last < progressInterval) return;
      last = watch.elapsed;
      onProgress(FileSearchResult(running: true, folders: folders, unreadable: unreadable));
    },
  );
  return FileSearchResult(
    running: false,
    folders: folders,
    unreadable: unreadable,
    limited: limited,
    error: walk.rootError == null ? null : AppException.from(walk.rootError!, action: 'Searching $root').message,
  );
}
