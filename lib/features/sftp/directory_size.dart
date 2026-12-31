import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/app_exception.dart';
import 'folder_walk.dart';

export 'folder_walk.dart';

enum DirectorySizeStatus {
  running('Calculating'),
  complete('Complete'),

  /// Finished, but some folders could not be read: the total is a lower bound.
  incomplete('Incomplete'),
  cancelled('Cancelled'),
  failed('Failed');

  const DirectorySizeStatus(this.label);
  final String label;

  bool get finished => this != running;
}

/// The progress or result of one calculation.
class DirectorySizeResult {
  const DirectorySizeResult({
    required this.path,
    required this.name,
    required this.status,
    required this.bytes,
    required this.files,
    required this.directories,
    required this.symlinks,
    required this.unreadable,
    required this.elapsed,
    required this.startedAt,
    this.currentPath,
    this.error,
    this.cached = false,
  });

  final String path;
  final String name;
  final DirectorySizeStatus status;
  final int bytes;
  final int files;

  /// Folders inside [path], not counting [path] itself.
  final int directories;

  /// Links found and not followed; their targets are not counted.
  final int symlinks;

  /// Folders that could not be listed (permission denied, vanished).
  final List<String> unreadable;
  final Duration elapsed;
  final DateTime startedAt;

  /// The folder being read while running.
  final String? currentPath;
  final String? error;

  /// True when this result is shown again from the cache, not just measured.
  final bool cached;

  DirectorySizeResult asCached() => DirectorySizeResult(
    path: path,
    name: name,
    status: status,
    bytes: bytes,
    files: files,
    directories: directories,
    symlinks: symlinks,
    unreadable: unreadable,
    elapsed: elapsed,
    startedAt: startedAt,
    error: error,
    cached: true,
  );
}

/// Adds up a folder's contents on request.
///
/// * Metadata only: one listing per folder, no file is opened.
/// * Links are counted and skipped, never followed, so a link loop cannot
///   recurse; a path seen twice is skipped as well, and depth is capped.
/// * A folder that cannot be read is listed in [DirectorySizeResult.unreadable]
///   and the result is marked incomplete, never complete.
/// * Up to [parallel] folders are listed at a time; progress is reported at
///   most every [progressInterval].
class DirectorySizeCalculator {
  DirectorySizeCalculator({
    required this.source,
    this.parallel = 4,
    this.maxDepth = 256,
    this.progressInterval = const Duration(milliseconds: 120),
  });

  final SizeWalkSource source;
  final int parallel;
  final int maxDepth;
  final Duration progressInterval;

  Future<DirectorySizeResult> run(
    String root, {
    required String name,
    SizeCancellation? cancellation,
    void Function(DirectorySizeResult progress)? onProgress,
  }) async {
    final started = DateTime.now();
    final watch = Stopwatch()..start();
    final cancel = cancellation ?? SizeCancellation();
    var bytes = 0;
    var files = 0;
    var dirs = 0;
    var links = 0;
    final unreadable = <String>[];
    var lastReport = Duration.zero;
    String? current;

    DirectorySizeResult snapshot(DirectorySizeStatus status, {String? error}) => DirectorySizeResult(
      path: root,
      name: name,
      status: status,
      bytes: bytes,
      files: files,
      directories: dirs,
      symlinks: links,
      unreadable: List.unmodifiable(unreadable),
      elapsed: watch.elapsed,
      startedAt: started,
      currentPath: status == DirectorySizeStatus.running ? current : null,
      error: error,
    );

    void report() {
      if (onProgress == null) return;
      if (watch.elapsed - lastReport < progressInterval) return;
      lastReport = watch.elapsed;
      onProgress(snapshot(DirectorySizeStatus.running));
    }

    final walk = await FolderWalk(source: source, parallel: parallel, maxDepth: maxDepth).run(
      root,
      cancellation: cancel,
      unreadable: unreadable,
      onFolder: (dir) => current = dir,
      onEntry: (_, e) {
        switch (e.kind) {
          case SizeWalkKind.file || SizeWalkKind.other:
            files++;
            bytes += e.size;
          case SizeWalkKind.directory:
            dirs++;
          case SizeWalkKind.symlink:
            links++;
        }
      },
      onFolderDone: report,
    );
    watch.stop();

    if (walk.rootError != null) {
      return snapshot(DirectorySizeStatus.failed, error: AppException.from(walk.rootError!).message);
    }
    if (cancel.isCancelled) return snapshot(DirectorySizeStatus.cancelled);
    return snapshot(unreadable.isEmpty ? DirectorySizeStatus.complete : DirectorySizeStatus.incomplete);
  }
}

/// Results kept for this run of the app, by pane source and path. Shown
/// again only with a "cached" label; nothing refreshes them in the
/// background.
class DirectorySizeCache extends Notifier<Map<String, DirectorySizeResult>> {
  @override
  Map<String, DirectorySizeResult> build() => const {};

  static String key(String sourceId, String path) => '$sourceId\u0000$path';

  DirectorySizeResult? lookup(String sourceId, String path) => state[key(sourceId, path)]?.asCached();

  void store(String sourceId, DirectorySizeResult result) {
    // Only a finished measurement is worth keeping; a cancelled one is not.
    if (result.status != DirectorySizeStatus.complete && result.status != DirectorySizeStatus.incomplete) return;
    state = {...state, key(sourceId, result.path): result};
  }

  void forget(String sourceId, String path) {
    final k = key(sourceId, path);
    if (!state.containsKey(k)) return;
    state = {...state}..remove(k);
  }
}

final directorySizeCacheProvider = NotifierProvider<DirectorySizeCache, Map<String, DirectorySizeResult>>(
  DirectorySizeCache.new,
);
