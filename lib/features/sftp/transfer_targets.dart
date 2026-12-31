import 'dart:io';

import 'package:path/path.dart' as p;

import '../../core/errors/app_exception.dart';
import '../../core/security/path_guard.dart';
import '../../core/utilities/batches.dart';
import '../../core/utilities/format.dart';
import '../../domain/entities/entities.dart';
import 'file_source.dart';
import 'transfer_conflict.dart';

/// Where the items of a transfer into one folder are written.
class TransferTargets {
  const TransferTargets(
    this.targets, {
    this.skipped = 0,
    this.refused = const [],
    this._policy = TransferConflictPolicy.overwrite,
    this._chosen = const {},
  });

  /// Each item, with the name it is written under.
  final List<(FileEntry, String)> targets;

  /// Items left out because the name is taken and the choice is to skip.
  final int skipped;

  /// Items left out because their names cannot be used there, with why.
  final List<AppException> refused;

  final TransferConflictPolicy _policy;

  /// What the user chose for single items.
  final Map<FileEntry, TransferConflictPolicy> _chosen;

  /// What the transfer of [entry] does about files that exist, now that the
  /// user has been asked: replace them, unless it depends on each file.
  TransferConflictPolicy conflictFor(FileEntry entry) {
    final chosen = _chosen[entry];
    // A folder whose files are to be asked about once they are known.
    if (chosen == TransferConflictPolicy.ask) return TransferConflictPolicy.ask;
    return switch (chosen ?? _policy) {
      final p && (TransferConflictPolicy.newer || TransferConflictPolicy.resume) => p,
      _ => TransferConflictPolicy.overwrite,
    };
  }

  /// What to tell the user about [refused], or null when nothing was.
  AppException? get refusal {
    if (refused.length <= 1) return refused.firstOrNull;
    return AppException(
      FailureKind.validation,
      'Not transferred: ${refused.length} names from the server cannot be used on this computer.',
      hint: refused.take(5).map((e) => e.message).join('\n'),
    );
  }
}

/// Chooses the name each of [entries] is written under in [dir] on [dest],
/// following [policy] when a name is taken there. With the policy to ask,
/// [resolve] gets the items whose names are taken and gives the choice for
/// each; null from it, or from this, means that nothing is transferred.
///
/// With [namesFromServer], each name is first checked as a file name for
/// [dest]: a server can send any name, and on Windows a name such as
/// `\\host\share\x` replaces the folder when joined to it. Even asking
/// whether that path exists sends the user's sign-in to the host, so names
/// are checked before anything in [dest] is looked at.
Future<TransferTargets?> chooseTransferTargets(
  List<FileEntry> entries,
  FileSource dest,
  String dir, {
  required TransferConflictPolicy policy,
  required bool namesFromServer,
  required Future<List<TransferConflictPolicy>?> Function(List<TransferConflict> conflicts) resolve,
}) async {
  final ctx = dest.pathContext;
  final refused = <AppException>[];
  final usable = <FileEntry>[];
  for (final e in entries) {
    final error = _refusal(ctx, dir, e.name, fromServer: namesFromServer);
    error == null ? usable.add(e) : refused.add(error);
  }
  // Names of items that go to the same folder at once must differ as well:
  // the same name can be chosen in two source folders.
  final taken = <String>{};
  final again = {
    for (final e in usable)
      if (!taken.add(_folded(ctx, e.name))) e,
  };
  // One round trip each, so asked together: a large selection does not
  // wait for hundreds of them in turn before anything starts.
  final exists = await inBatches(usable, (e) => dest.exists(ctx.join(dir, e.name)));
  final clashes = {
    for (var i = 0; i < usable.length; i++)
      if (exists[i]) usable[i],
  };
  Future<TransferTargets> all({
    bool renameClashes = false,
    Map<FileEntry, TransferConflictPolicy> chosen = const {},
  }) async {
    final out = <(FileEntry, String)>[];
    for (final e in usable) {
      if (chosen[e] == TransferConflictPolicy.skip) continue;
      final rename =
          again.contains(e) || (renameClashes && clashes.contains(e)) || chosen[e] == TransferConflictPolicy.rename;
      out.add((e, rename ? await _freeName(dest, dir, e.name, taken) : e.name));
    }
    return TransferTargets(out, refused: refused, policy: policy, chosen: chosen);
  }

  if (clashes.isEmpty) return all();
  switch (policy) {
    case TransferConflictPolicy.overwrite:
    // These depend on what each file is: seen to when it is copied.
    case TransferConflictPolicy.newer:
    case TransferConflictPolicy.resume:
      return all();
    case TransferConflictPolicy.skip:
      final out = [
        for (final target in (await all()).targets)
          if (!clashes.contains(target.$1) || again.contains(target.$1)) target,
      ];
      return TransferTargets(out, skipped: usable.length - out.length, refused: refused, policy: policy);
    case TransferConflictPolicy.rename:
      return all(renameClashes: true);
    case TransferConflictPolicy.ask:
      // One with a name that another item here has gets a new one anyway.
      final open = clashes.difference(again).toList();
      if (open.isEmpty) return all();
      final there = await _existing(dest, dir, open);
      final choices = await resolve([
        for (final (i, e) in open.indexed)
          TransferConflict(
            name: e.name,
            isDirectory: e.isDirectory,
            incoming: FileVersion(size: e.size, modified: e.modified),
            existing: there[i] == null ? null : FileVersion(size: there[i]!.size, modified: there[i]!.modified),
            existingIsDirectory: there[i]?.isDirectory,
          ),
      ]);
      return choices == null ? null : all(chosen: Map.fromIterables(open, choices));
  }
}

/// What has the name of each of [entries] in [dir], for showing the user;
/// null for one that cannot be read or found.
Future<List<FileEntry?>> _existing(FileSource dest, String dir, List<FileEntry> entries) async {
  final List<FileEntry> listed;
  try {
    // Once for all of them; the folder is mostly on show anyway.
    listed = await dest.list(dir);
  } on Object {
    return List.filled(entries.length, null);
  }
  final ctx = dest.pathContext;
  final exact = {for (final e in listed) e.name: e};
  final folded = {for (final e in listed) _folded(ctx, e.name): e};
  return [for (final e in entries) exact[e.name] ?? folded[_folded(ctx, e.name)]];
}

/// [name] as the file systems of [ctx] compare it: without regard to letter case
/// on Windows and macOS.
String _folded(p.Context ctx, String name) =>
    ctx.style == p.Style.windows || (Platform.isMacOS && ctx.style == p.context.style) ? name.toLowerCase() : name;

/// Why [name] cannot be written in [dir], or null when it can.
AppException? _refusal(p.Context ctx, String dir, String name, {required bool fromServer}) {
  if (fromServer) {
    try {
      PathGuard.child(dir, name, context: ctx);
    } on AppException catch (e) {
      return e;
    }
  }
  if (_staysIn(ctx, dir, ctx.join(dir, name))) return null;
  return AppException(FailureKind.validation, 'Refused the file name "${printable(name)}": it leaves the folder.');
}

/// Whether [path], a name joined to [dir], still starts where [dir] does:
/// a name that is a path of its own replaces the folder when joined.
bool _staysIn(p.Context ctx, String dir, String path) =>
    ctx.rootPrefix(path) == ctx.rootPrefix(dir) && (PathGuard.isNetworkPath(dir) || !PathGuard.isNetworkPath(path));

/// `report.pdf` → `report (1).pdf`, the first name not yet taken, on [dest]
/// or by another item of this transfer ([taken], as [_folded] gives them).
/// [name] has been checked, and the numbered names start the same way.
Future<String> _freeName(FileSource dest, String dir, String name, Set<String> taken) async {
  final ctx = dest.pathContext;
  final ext = name.startsWith('.') ? '' : ctx.extension(name);
  final stem = ext.isEmpty ? name : name.substring(0, name.length - ext.length);
  for (var i = 1; i < 1000; i++) {
    final candidate = '$stem ($i)$ext';
    if (taken.contains(_folded(ctx, candidate)) || await dest.exists(ctx.join(dir, candidate))) continue;
    taken.add(_folded(ctx, candidate));
    return candidate;
  }
  return '$stem (${DateTime.now().millisecondsSinceEpoch})$ext';
}
