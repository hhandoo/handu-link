import '../../domain/entities/entities.dart';

/// What is known about one of two files that want the same name.
class FileVersion {
  const FileVersion({this.size, this.modified});
  final int? size;
  final DateTime? modified;
}

/// An item whose name is taken at the destination, for the user to decide
/// about.
class TransferConflict {
  TransferConflict({
    required this.name,
    this.isDirectory = false,
    required this.incoming,
    this.existing,
    this.existingIsDirectory,
    this.load,
  });

  /// The name, or the path inside the transferred folder.
  final String name;
  final bool isDirectory;
  final FileVersion incoming;

  /// What is there; null when not known (yet, see [load]).
  FileVersion? existing;

  /// Whether that is a folder; null when not known.
  final bool? existingIsDirectory;

  /// Finds [existing] out, when it is only looked up for what is on screen.
  final Future<FileVersion?> Function()? load;

  /// A folder in the place of a file, or the other way round: neither can
  /// replace the other.
  bool get differsInKind => existingIsDirectory != null && existingIsDirectory != isDirectory;

  /// What is there could be the beginning of what comes.
  bool get canContinue {
    final there = existing?.size, mine = incoming.size;
    return !isDirectory && there != null && mine != null && there > 0 && there < mine;
  }

  /// The choices that make sense here. In a folder, all but skipping and
  /// keeping both are about the files in it.
  List<TransferConflictPolicy> get choices => [
    if (!differsInKind) ...[
      if (isDirectory) TransferConflictPolicy.ask,
      TransferConflictPolicy.overwrite,
      TransferConflictPolicy.newer,
      if (isDirectory || canContinue) TransferConflictPolicy.resume,
    ],
    TransferConflictPolicy.rename,
    TransferConflictPolicy.skip,
  ];

  /// [policy], chosen for many, as it applies to this one; null when it
  /// does not and this one needs a choice of its own.
  TransferConflictPolicy? fit(TransferConflictPolicy? policy) {
    if (policy == null || choices.contains(policy)) return policy;
    // Continuing looks at what is there when it is copied: one of the same
    // size is left alone, and it asks again about any other.
    return policy == TransferConflictPolicy.resume && !differsInKind ? policy : null;
  }
}
