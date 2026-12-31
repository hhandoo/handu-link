import 'package:collection/collection.dart';

import 'sftp_profile.dart';

T _parse<T extends Enum>(List<T> values, Object? name, T fallback) =>
    values.firstWhereOrNull((e) => e.name == name) ?? fallback;

enum TransferDirection {
  upload,
  download;

  static TransferDirection parse(String? v) => _parse(values, v, download);
}

enum TransferStatus {
  /// Waits for its turn.
  queued,

  /// Has a connection and a turn.
  running,

  /// Stopped by the user, or waiting for a decision (see the failure).
  paused,

  /// Stopped by something else, such as a dropped connection; what has
  /// arrived is kept and it can continue.
  interrupted,
  completed,
  failed,
  cancelled;

  bool get isFinished => this == completed || this == failed || this == cancelled;

  /// A name this version does not know is something it cannot run by itself.
  static TransferStatus parse(String? v) => _parse(values, v, interrupted);
}

/// Which waiting transfers go first; within one, the queue's order counts.
enum TransferPriority {
  low(-1, 'Low'),
  normal(0, 'Normal'),
  high(1, 'High');

  const TransferPriority(this.value, this.label);
  final int value;
  final String label;

  static TransferPriority parse(int? v) => values.firstWhereOrNull((e) => e.value == v) ?? normal;
}

enum TransferFileStatus {
  pending,

  /// Copying has begun; a partial file may exist.
  active,

  /// All bytes have arrived and the partial is being put in place.
  finishing,
  done,
  failed,
  skipped,

  /// Something is at the destination and the user has to choose.
  conflict;

  bool get isSettled => this == done || this == skipped;

  static TransferFileStatus parse(String? v) => _parse(values, v, pending);
}

/// What stopped a transfer or one file of it.
enum TransferFailureKind {
  connectionLost,
  disconnected,
  timeout,

  /// The server refused the login.
  authentication,

  /// Signing in needs the user: a password, a passphrase, a code, a touch.
  signInNeeded,
  hostKey,

  /// The saved connection now leads to another server.
  serverChanged,

  /// No saved connection to sign in with again.
  notSaved,

  /// The app was closed.
  appClosed,
  notFound,
  permissionDenied,
  noSpace,

  /// The source is not what it was when copying began.
  sourceChanged,

  /// The destination is not what it was when the copy was planned.
  destinationChanged,

  /// The partial file does not match the source.
  damagedPartial,
  checksumMismatch,
  exists,
  localRead,
  localWrite,

  /// Cannot be transferred at all: not a regular file, a refused name.
  invalid,

  /// Some files of a folder failed.
  partly,
  server,
  unknown;

  static TransferFailureKind? parse(String? v) => v == null ? null : _parse(values, v, unknown);
}

/// How far the copy was checked against its source.
enum TransferVerification {
  none,

  /// The size matches.
  size,

  /// The SHA-256 the server computed matches the one computed here.
  sha256,

  /// SHA-256 was asked for, but the server could not compute it: only the
  /// size was compared.
  sizeOnly;

  static TransferVerification parse(String? v) => _parse(values, v, none);
}

/// What the user saw at the destination when agreeing to a copy: nothing, or
/// a file of a certain size and time (seconds since the epoch).
class TransferExpectation {
  const TransferExpectation.nothing() : size = null, modified = null;
  const TransferExpectation.file({required int this.size, required this.modified});

  /// Null when nothing is to be there.
  final int? size;

  /// Null when the server does not tell.
  final int? modified;

  bool get isNothing => size == null;

  Map<String, Object?> toJson() => {'size': size, 'modified': modified};

  /// Anything unclear reads as "nothing there", which replaces nothing.
  static TransferExpectation? fromJson(Object? json) => switch (json) {
    null => null,
    {'size': final int size, 'modified': final int? modified} => .file(size: size, modified: modified),
    _ => const .nothing(),
  };

  @override
  bool operator ==(Object other) => other is TransferExpectation && other.size == size && other.modified == modified;

  @override
  int get hashCode => Object.hash(size, modified);
}

/// What the user chose for one transfer.
class TransferOptions {
  const TransferOptions({
    this.conflict = TransferConflictPolicy.overwrite,
    this.preserveTimestamps = true,
    this.preservePermissions = false,
    this.verifyChecksum = false,
    this.destination,
  });

  /// What to do with a file that is at the destination already. The default
  /// is for a caller that has asked the user: `overwrite` replaces what was
  /// there when the transfer began, never something that appeared later.
  final TransferConflictPolicy conflict;

  /// Give each copied file the modification time of its source.
  final bool preserveTimestamps;

  /// Give copies exactly the permissions of their source. Without it an
  /// upload gets the source's as far as the server's defaults allow, and a
  /// download this computer's defaults; private files stay private.
  final bool preservePermissions;

  /// Compare SHA-256 checksums where the server can compute one.
  final bool verifyChecksum;

  /// For a single file: what must be at the destination, both when copying
  /// begins and when the copy is put in place. Anything else there is left
  /// alone and the transfer fails.
  final TransferExpectation? destination;

  /// These, whatever is at the destination by now.
  TransferOptions withoutExpectation() => TransferOptions(
    conflict: conflict,
    preserveTimestamps: preserveTimestamps,
    preservePermissions: preservePermissions,
    verifyChecksum: verifyChecksum,
  );

  TransferOptions copyWith({TransferConflictPolicy? conflict}) => TransferOptions(
    conflict: conflict ?? this.conflict,
    preserveTimestamps: preserveTimestamps,
    preservePermissions: preservePermissions,
    verifyChecksum: verifyChecksum,
    destination: destination,
  );

  Map<String, Object?> toJson() => {
    'conflict': conflict.name,
    'preserveTimestamps': preserveTimestamps,
    'preservePermissions': preservePermissions,
    'verifyChecksum': verifyChecksum,
    if (destination != null) 'destination': destination!.toJson(),
  };

  static TransferOptions fromJson(Map<String, Object?> j) => TransferOptions(
    // An unknown name reads as "ask", which never replaces anything.
    conflict: TransferConflictPolicy.parse(j['conflict'] as String?),
    preserveTimestamps: j['preserveTimestamps'] as bool? ?? true,
    preservePermissions: j['preservePermissions'] as bool? ?? false,
    verifyChecksum: j['verifyChecksum'] as bool? ?? false,
    destination: TransferExpectation.fromJson(j['destination']),
  );
}

/// Which server a transfer belongs to: its saved record and its address,
/// without anything secret.
class TransferServer {
  const TransferServer({
    this.connectionId,
    this.sftpConnectionId,
    required this.label,
    required this.host,
    required this.port,
    required this.username,
    this.hostKey,
  });

  /// The saved SSH connection, or the saved SFTP server; both null for a
  /// quick connection.
  final String? connectionId;
  final String? sftpConnectionId;
  final String label;
  final String host;
  final int port;
  final String username;

  /// `SHA256:` fingerprint of its host key.
  final String? hostKey;

  bool get isSaved => connectionId != null || sftpConnectionId != null;

  String get address => port == 22 ? '$username@$host' : '$username@$host:$port';

  /// Transfers with the same key reconnect together.
  String get key => connectionId != null
      ? 'ssh:$connectionId'
      : sftpConnectionId != null
      ? 'sftp:$sftpConnectionId'
      : 'quick:${address.toLowerCase()}#${hostKey ?? ''}';

  /// Whether [other] is certainly the same account on the same server.
  bool isSameServer(TransferServer other) =>
      username == other.username &&
      host.toLowerCase() == other.host.toLowerCase() &&
      port == other.port &&
      (hostKey == null || other.hostKey == null ? key == other.key : hostKey == other.hostKey);

  /// This saved record at the address and with the host key of [other].
  TransferServer movedTo(TransferServer other) => TransferServer(
    connectionId: connectionId,
    sftpConnectionId: sftpConnectionId,
    label: label,
    host: other.host,
    port: other.port,
    username: other.username,
    hostKey: other.hostKey,
  );

  TransferServer withHostKey(String? value) => TransferServer(
    connectionId: connectionId,
    sftpConnectionId: sftpConnectionId,
    label: label,
    host: host,
    port: port,
    username: username,
    hostKey: value,
  );
}

/// One file or folder of a transfer. Mutable: a folder can hold a hundred
/// thousand of them, and progress changes one many times a second.
class TransferFile {
  TransferFile({
    required this.seq,
    required this.path,
    this.isDirectory = false,
    this.status = TransferFileStatus.pending,
    this.size = 0,
    this.modified,
    this.mode,
    this.transferred = 0,
    this.synced = 0,
    this.replaces = false,
    this.targetName,
    this.appendFrom,
    this.inPlace = false,
    this.note,
  });

  final int seq;

  /// Relative to the transferred folder, `/` between names; empty for the
  /// transferred item itself.
  final String path;
  final bool isDirectory;
  TransferFileStatus status;

  /// The source's size and modification time (seconds since the epoch) when
  /// copying began.
  int size;
  int? modified;

  /// The permissions the finished copy gets; null leaves the default.
  int? mode;
  int transferred;

  /// How much was forced to disk.
  int synced;

  /// Replacing what is at the destination was agreed to.
  bool replaces;

  /// The name used instead of the source's when both files are kept.
  String? targetName;

  /// Set when continuing a file that was at the destination: its length
  /// then. It is never made shorter than this.
  int? appendFrom;

  /// Written straight into the destination, which cannot be continued.
  bool inPlace;

  /// Why it was skipped or failed.
  String? note;

  /// A partial file of its own may be lying around.
  bool get mayHavePartial =>
      !isDirectory &&
      !status.isSettled &&
      (transferred > 0 ||
          status == TransferFileStatus.active ||
          status == TransferFileStatus.finishing ||
          status == TransferFileStatus.conflict ||
          status == TransferFileStatus.failed);
}

/// A transfer as it is stored.
class TransferRecord {
  const TransferRecord({
    required this.id,
    required this.direction,
    required this.isDirectory,
    required this.localPath,
    required this.remotePath,
    required this.status,
    required this.server,
    required this.position,
    this.priority = TransferPriority.normal,
    this.totalBytes = 0,
    this.transferredBytes = 0,
    this.filesTotal = 0,
    this.filesDone = 0,
    this.filesSkipped = 0,
    this.planned = false,
    this.options = const TransferOptions(),
    this.verification = TransferVerification.none,
    this.note,
    this.retryCount = 0,
    this.active = Duration.zero,
    this.failureKind,
    this.failureMessage,
    this.failureDetail,
    this.discardPending = false,
    this.removed = false,
    required this.createdAt,
    this.startedAt,
    required this.updatedAt,
    this.finishedAt,
  });

  final String id;
  final TransferDirection direction;
  final bool isDirectory;
  final String localPath;
  final String remotePath;
  final TransferStatus status;
  final TransferServer server;
  final int position;
  final TransferPriority priority;
  final int totalBytes;
  final int transferredBytes;
  final int filesTotal;
  final int filesDone;
  final int filesSkipped;

  /// The folder has been listed; its files are stored.
  final bool planned;
  final TransferOptions options;
  final TransferVerification verification;

  /// Something worth saying about how it was done.
  final String? note;
  final int retryCount;
  final Duration active;
  final TransferFailureKind? failureKind;
  final String? failureMessage;
  final String? failureDetail;

  /// Cancelled, with a partial file on the server still to be removed.
  final bool discardPending;

  /// Off the list; kept only for [discardPending].
  final bool removed;
  final DateTime createdAt;
  final DateTime? startedAt;
  final DateTime updatedAt;
  final DateTime? finishedAt;
}
