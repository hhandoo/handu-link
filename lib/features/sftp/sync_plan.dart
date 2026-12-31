import 'folder_compare.dart';

enum SyncDirection {
  upload('Upload changes'),
  download('Download changes'),
  both('Both ways, newer wins');

  const SyncDirection(this.label);
  final String label;
}

enum SyncActionKind { makeFolder, create, replace, delete }

/// One step of a synchronisation.
class SyncAction {
  const SyncAction({
    required this.path,
    required this.kind,
    required this.onServer,
    this.isDirectory = false,
    this.source,
    this.target,
    this.replacesNewer = false,
  });

  /// Relative to both folders.
  final String path;
  final SyncActionKind kind;

  /// Whether it changes the server; otherwise this computer.
  final bool onServer;
  final bool isDirectory;

  /// What is copied, as it was when the folders were compared.
  final SideEntry? source;

  /// What is replaced or deleted, likewise.
  final SideEntry? target;

  /// An older file would take the place of a newer one.
  final bool replacesNewer;

  bool get isCopy => kind == SyncActionKind.create || kind == SyncActionKind.replace;
  bool get isDeletion => kind == SyncActionKind.delete;
  int get bytes => isCopy ? source!.size : (isDeletion ? target!.size : 0);
}

/// Numbers to show before anything is done.
typedef SyncTotals = ({
  int uploads,
  int downloads,
  int replaced,
  int folders,
  int bytes,
  int deletions,
  int deletedBytes,
});

/// Everything a synchronisation would do. Nothing in it is done before the
/// user has seen it; see `FolderSyncs`.
class SyncPlan {
  const SyncPlan._({
    required this.comparison,
    required this.direction,
    required this.copies,
    required this.deletions,
    required this.undecided,
    required this.leftAlone,
  });

  final FolderComparison comparison;
  final SyncDirection direction;

  /// Folders to make and files to copy; a folder comes before what is in it.
  final List<SyncAction> copies;

  /// Only with mirroring; a folder comes before what is in it here as well.
  final List<SyncAction> deletions;

  /// Differences nobody but the user can settle, with why.
  final List<({String path, String reason})> undecided;

  /// How many are only at the destination and stay there.
  final int leftAlone;

  bool get isEmpty => copies.isEmpty && deletions.isEmpty;

  /// Why nothing may be deleted after [comparison], or null when it may:
  /// what was not seen on one side must not be taken for missing there.
  static String? mirrorRefusal(FolderComparison comparison, SyncDirection direction) {
    if (direction == SyncDirection.both) return 'Both ways, nothing is ever deleted.';
    if (comparison.isComplete) return null;
    return 'Some folders could not be read, so nothing can be deleted safely.';
  }

  /// What it takes to synchronise the differences at [chosen] paths. With
  /// [mirror], what is only at the destination is deleted there.
  static SyncPlan of(
    FolderComparison comparison,
    SyncDirection direction, {
    required Set<String> chosen,
    bool mirror = false,
  }) {
    final mirrored = mirror && mirrorRefusal(comparison, direction) == null;
    final copies = <SyncAction>[], undecided = <({String path, String reason})>[];
    final extra = <FolderDifference>[];
    // Files chosen without the new folders they are in still need those.
    final needed = {for (final path in chosen) ..._above(path)};
    for (final d in comparison.differences) {
      final wanted = chosen.contains(d.path);
      if (!wanted && !(d.isDirectory && needed.contains(d.path))) continue;
      final toServer = switch (direction) {
        SyncDirection.upload => true,
        SyncDirection.download => false,
        SyncDirection.both => switch (d.kind) {
          DifferenceKind.onlyHere => true,
          DifferenceKind.onlyServer => false,
          _ => d.newer > 0,
        },
      };
      final source = toServer ? d.here : d.there, target = toServer ? d.there : d.here;
      if (d.kind == DifferenceKind.otherKind) {
        undecided.add((path: d.path, reason: 'a file on one side and a folder on the other'));
      } else if (source == null) {
        if (wanted) extra.add(d);
      } else if (source.isDirectory) {
        copies.add(SyncAction(path: d.path, kind: SyncActionKind.makeFolder, onServer: toServer, isDirectory: true));
      } else if (direction == SyncDirection.both && target != null && d.newer == 0) {
        undecided.add((path: d.path, reason: 'they differ, and neither is newer'));
      } else {
        copies.add(
          SyncAction(
            path: d.path,
            kind: target == null ? SyncActionKind.create : SyncActionKind.replace,
            onServer: toServer,
            source: source,
            target: target,
            replacesNewer: target != null && (toServer ? d.newer < 0 : d.newer > 0),
          ),
        );
      }
    }
    final deletions = mirrored ? _deletions(comparison, direction, extra) : const <SyncAction>[];
    return SyncPlan._(
      comparison: comparison,
      direction: direction,
      copies: copies,
      deletions: deletions,
      undecided: undecided,
      leftAlone: extra.length - deletions.length,
    );
  }

  static List<SyncAction> _deletions(FolderComparison c, SyncDirection direction, List<FolderDifference> extra) {
    final onServer = direction == SyncDirection.upload;
    final chosen = {for (final d in extra) d.path};
    // A folder stays when anything in it does: something that was not
    // chosen, or that took no part in the comparison.
    final kept = {
      for (final d in c.differences)
        if (!chosen.contains(d.path)) ..._above(d.path),
      for (final l in c.leftOut) ..._above(l.path),
    };
    return [
      for (final d in extra)
        if (!d.isDirectory || !kept.contains(d.path))
          SyncAction(
            path: d.path,
            kind: SyncActionKind.delete,
            onServer: onServer,
            isDirectory: d.isDirectory,
            target: onServer ? d.there : d.here,
          ),
    ];
  }

  /// The folders [path] is in.
  static Iterable<String> _above(String path) sync* {
    for (var i = path.lastIndexOf('/'); i > 0; i = path.lastIndexOf('/', i - 1)) {
      yield path.substring(0, i);
    }
  }

  /// What is ticked at first: all but copies that would put an older file in
  /// the place of a newer one.
  Set<SyncAction> get usual => {
    for (final a in copies)
      if (!a.replacesNewer) a,
    ...deletions,
  };

  /// [selected] with [action] ticked or not, and what depends on it: a file
  /// needs its folder made, and a folder is only deleted when empty.
  Set<SyncAction> toggled(Set<SyncAction> selected, SyncAction action, {required bool on}) {
    final above = _above(action.path).toSet();
    bool below(SyncAction a) => a.path.startsWith('${action.path}/');
    final out = {...selected};
    if (!action.isDeletion) {
      for (final a in copies) {
        if (identical(a, action) || (action.isDirectory && below(a) && (!on || !a.replacesNewer))) {
          on ? out.add(a) : out.remove(a);
        } else if (on && a.isDirectory && above.contains(a.path)) {
          out.add(a);
        }
      }
      return out;
    }
    for (final a in deletions) {
      if (identical(a, action) || (action.isDirectory && below(a))) {
        on ? out.add(a) : out.remove(a);
      } else if (!on && above.contains(a.path)) {
        out.remove(a);
      }
    }
    return out;
  }

  SyncTotals totals(Set<SyncAction> selected) {
    var uploads = 0, downloads = 0, replaced = 0, folders = 0, bytes = 0, deleted = 0, deletedBytes = 0;
    for (final a in selected) {
      switch (a.kind) {
        case SyncActionKind.makeFolder:
          folders++;
        case SyncActionKind.create || SyncActionKind.replace:
          a.onServer ? uploads++ : downloads++;
          if (a.kind == SyncActionKind.replace) replaced++;
          bytes += a.bytes;
        case SyncActionKind.delete:
          deleted++;
          deletedBytes += a.bytes;
      }
    }
    return (
      uploads: uploads,
      downloads: downloads,
      replaced: replaced,
      folders: folders,
      bytes: bytes,
      deletions: deleted,
      deletedBytes: deletedBytes,
    );
  }
}
