import 'dart:async';

import 'package:path/path.dart' as p;

import '../../core/utilities/format.dart';
import '../../domain/entities/entities.dart';
import '../ssh/ssh_connection.dart';
import 'transfer_conflict.dart';
import 'transfer_failure.dart';
import 'transfer_meter.dart';

/// What a transfer that is not finished is doing right now, finer than its
/// status: the steps of a recovery, and of starting and ending.
enum TransferPhase {
  /// Nothing to add to the status.
  none(''),
  scanning('Listing the folder'),
  connectionLost('Connection lost'),

  /// See [TransferTask.retryAt].
  waitingToReconnect('Waiting to reconnect'),
  reconnecting('Reconnecting'),
  authenticating('Authenticating'),
  restoringSftp('Restoring SFTP session'),

  /// Comparing what has arrived with the source.
  validating('Validating the partial file'),
  resuming('Resuming'),
  transferring('Transferring'),

  /// Comparing checksums.
  verifying('Verifying'),
  finishing('Finishing'),

  /// Reconnecting needs the user; the failure says what for.
  needsAttention('Needs attention'),

  /// Something is at the destination; see [TransferTask.conflicts].
  needsDecision('Waiting for your decision');

  const TransferPhase(this.label);
  final String label;
}

class TransferTask {
  TransferTask({
    required this.id,
    required this.direction,
    required this.localPath,
    required this.remotePath,
    required this.isDirectory,
    this.connection,
    TransferServer? server,
    this.options = const TransferOptions(),
    DateTime? createdAt,
  }) : assert(connection != null || server != null),
       _server = server,
       createdAt = createdAt ?? DateTime.now();

  /// A transfer stored by an earlier run of the app.
  factory TransferTask.fromRecord(TransferRecord r) =>
      TransferTask(
          id: r.id,
          direction: r.direction,
          localPath: r.localPath,
          remotePath: r.remotePath,
          isDirectory: r.isDirectory,
          server: r.server,
          options: r.options,
          createdAt: r.createdAt,
        )
        ..status = r.status
        ..position = r.position
        ..priority = r.priority
        ..totalBytes = r.totalBytes
        ..transferredBytes = r.transferredBytes
        ..filesTotal = r.filesTotal
        ..filesDone = r.filesDone
        .._storedSkipped = r.filesSkipped
        ..planned = r.planned
        ..verification = r.verification
        ..note = r.note
        ..retryCount = r.retryCount
        ..meter = TransferMeter(before: r.active)
        ..failure = r.failureKind == null
            ? null
            : TransferFailure(r.failureKind!, r.failureMessage ?? '', detail: r.failureDetail)
        ..discardPending = r.discardPending
        ..removed = r.removed
        ..startedAt = r.startedAt
        ..updatedAt = r.updatedAt
        ..finishedAt = r.finishedAt;

  final String id;
  final TransferDirection direction;
  final String localPath;
  final String remotePath;
  final bool isDirectory;

  /// The connection it uses, or used last; null after a restart, until it
  /// has a new one.
  SshConnection? connection;

  TransferServer? _server;

  /// The server it belongs to, known without a connection.
  TransferServer get server => _server ??= serverOf(connection!);
  set server(TransferServer value) => _server = value;

  /// Names the server [connection] leads to, without anything secret.
  static TransferServer serverOf(SshConnection connection) {
    final t = connection.target;
    return TransferServer(
      connectionId: t.profileId,
      sftpConnectionId: t.sftpProfileId,
      label: t.label,
      host: t.host,
      port: t.port,
      username: t.username,
      hostKey: connection.hostKeyFingerprint,
    );
  }

  TransferOptions options;

  /// Give each copied file the modification time of its source.
  bool get preserveTimestamps => options.preserveTimestamps;

  TransferStatus status = TransferStatus.queued;
  TransferPhase phase = TransferPhase.none;

  /// When the next attempt to reconnect begins, in
  /// [TransferPhase.waitingToReconnect].
  DateTime? retryAt;

  /// Which attempt to reconnect this is, from 1, and how many there may be.
  int reconnectAttempt = 0;
  int reconnectAttempts = 0;

  /// It continued from a partial file in this run of the app.
  bool resumed = false;

  /// Order in the queue, lowest first, within a [priority].
  int position = 0;
  TransferPriority priority = TransferPriority.normal;
  int totalBytes = 0;
  int transferredBytes = 0;
  int filesTotal = 0;
  int filesDone = 0;
  String? currentFile;

  /// Why it stopped, or stays stopped; null while all is well.
  TransferFailure? failure;

  /// The message of [failure].
  String? get error => failure?.message;
  set error(String? message) =>
      failure = message == null ? null : TransferFailure(TransferFailureKind.unknown, message);

  /// How far the finished copy was checked against its source.
  TransferVerification verification = TransferVerification.none;

  /// Something worth knowing about how it was done, such as a partial file
  /// that could not be used.
  String? note;

  /// How often it was started again after stopping.
  int retryCount = 0;

  /// Paths on the source side left out, with why, shown with the result:
  /// entries that are not regular files, links that are not followed, names
  /// this computer cannot use or takes for one already saved, and files left
  /// alone at the destination.
  final skipped = <({String path, String reason})>[];
  int _storedSkipped = 0;

  /// [skipped]'s length; also known before the files are loaded after a
  /// restart, when [skipped] is still empty.
  int get skippedCount => skipped.isEmpty ? _storedSkipped : skipped.length;

  /// Files of a folder that failed; the others were copied.
  Iterable<TransferFile> get failedFiles => files.where((f) => f.status == TransferFileStatus.failed);

  /// Files whose destination is taken, waiting for a decision.
  Iterable<TransferFile> get conflicts => files.where((f) => f.status == TransferFileStatus.conflict);

  /// The files and folders in it, once listed (and loaded: after a restart,
  /// see `TransferQueue.loadFiles`). Those already copied are dropped when a
  /// transfer has completed.
  List<TransferFile> files = [];
  bool filesLoaded = false;

  /// What the user chose for [conflicts], by [TransferFile.seq]; applied when
  /// the transfer goes on.
  final decisions = <int, TransferConflictPolicy>{};

  /// What was found at the destinations of [conflicts], by
  /// [TransferFile.seq]; not kept over a restart.
  final taken = <int, FileVersion>{};

  /// The folder has been listed completely.
  bool planned = false;

  /// Cancelled, with partial files on the server still to be removed.
  bool discardPending = false;

  /// Off the list, kept only for [discardPending].
  bool removed = false;

  /// A restart after a decision or a server that changed: the user has said
  /// that this server is the right one.
  bool serverAccepted = false;

  /// The reason given for an entry that is not a regular file.
  static const notRegularFile = 'not a regular file';

  /// "skipped 2 special files", "skipped 3 items", or null when nothing was
  /// skipped.
  String? get skippedNote {
    final n = skippedCount;
    if (n == 0) return null;
    final special = skipped.isNotEmpty && skipped.every((s) => s.reason == notRegularFile);
    return 'skipped ${plural(n, special ? 'special file' : 'item')}';
  }

  /// A line for each skipped entry, its name and why; the first [limit].
  String skippedDetails({int limit = 12}) => [
    for (final s in skipped.take(limit)) '${printable(p.posix.basename(s.path))}: ${s.reason}',
    if (skipped.length > limit) 'and ${skipped.length - limit} more',
  ].join('\n');

  final DateTime createdAt;
  DateTime? startedAt;
  DateTime updatedAt = DateTime.now();
  DateTime? finishedAt;

  /// Measures speed and time while bytes move.
  TransferMeter meter = TransferMeter();

  Completer<void>? _done;

  /// Completes when the transfer is over: completed, failed or cancelled.
  /// A transfer that is interrupted or paused is not over; one that is
  /// retried after failing starts anew.
  Future<void> get done => status.isFinished ? Future.value() : (_done ??= Completer<void>()).future;

  void markDone() {
    _done?.complete();
    _done = null;
  }

  /// Where the copy is or will be: beside [localPath] or [remotePath] when a
  /// file got another name to keep both. Known once the files are loaded.
  String get destination {
    final up = direction == TransferDirection.upload;
    final path = up ? remotePath : localPath;
    final name = isDirectory ? null : files.firstOrNull?.targetName;
    final context = up ? p.posix : p.context;
    return name == null ? path : context.join(context.dirname(path), name);
  }

  String get name => p.basename(direction == TransferDirection.upload ? localPath : remotePath);
  double get progress => totalBytes == 0
      ? (status == TransferStatus.completed ? 1 : 0)
      : (transferredBytes / totalBytes).clamp(0, 1).toDouble();

  /// Waiting for a turn or running. A paused or interrupted transfer is
  /// neither active nor finished.
  bool get isActive => status == TransferStatus.queued || status == TransferStatus.running;
  bool get isStopped => status == TransferStatus.paused || status == TransferStatus.interrupted;
  bool get isFinished => status.isFinished;

  bool get isConnected => connection?.isConnected ?? false;

  /// [connection] while it can still be used: not when it is being closed,
  /// which takes a moment.
  SshConnection? get openConnection {
    final c = connection;
    return c != null && c.isConnected && !c.closedByUser ? c : null;
  }

  /// The app is trying by itself to get the connection back.
  bool get isRecovering =>
      status == TransferStatus.interrupted &&
      (phase == TransferPhase.waitingToReconnect ||
          phase == TransferPhase.reconnecting ||
          phase == TransferPhase.authenticating ||
          phase == TransferPhase.restoringSftp);

  /// Now, while bytes move; over the time they moved, once it is over.
  double get bytesPerSecond {
    if (status == TransferStatus.running) return phase == TransferPhase.transferring ? meter.rate : 0;
    if (!isFinished) return 0;
    final ms = meter.active.inMilliseconds;
    return ms <= 0 ? 0 : transferredBytes * 1000 / ms;
  }

  /// Time left at the present speed; null while nothing moves.
  Duration? get remaining {
    if (status != TransferStatus.running || totalBytes == 0) return null;
    final rate = bytesPerSecond;
    if (rate <= 0) return null;
    final left = (totalBytes - transferredBytes).clamp(0, totalBytes);
    return Duration(milliseconds: (left / rate * 1000).round());
  }

  /// Whether the server is saved, so that it can be connected to again.
  bool canReconnect = false;

  TransferRecord toRecord() => TransferRecord(
    id: id,
    direction: direction,
    isDirectory: isDirectory,
    localPath: localPath,
    remotePath: remotePath,
    status: status,
    server: server,
    position: position,
    priority: priority,
    totalBytes: totalBytes,
    transferredBytes: transferredBytes,
    filesTotal: filesTotal,
    filesDone: filesDone,
    filesSkipped: skippedCount,
    planned: planned,
    options: options,
    verification: verification,
    note: note,
    retryCount: retryCount,
    active: meter.active,
    failureKind: failure?.kind,
    failureMessage: failure?.message,
    failureDetail: failure?.detail,
    discardPending: discardPending,
    removed: removed,
    createdAt: createdAt,
    startedAt: startedAt,
    updatedAt: updatedAt,
    finishedAt: finishedAt,
  );
}

/// What came of a transfer, for the caller of `TransferQueue.transferFile`.
class TransferOutcome {
  const TransferOutcome({required this.task, required this.status, this.failure});

  final TransferTask task;

  /// Completed, failed or cancelled.
  final TransferStatus status;
  final TransferFailure? failure;

  bool get isCompleted => status == TransferStatus.completed;

  /// The path of the copy, which has another name than asked for when both
  /// files were kept.
  String get destination => task.destination;

  /// Completed without copying: the destination was left as it was, as the
  /// conflict policy said.
  bool get wasSkipped => isCompleted && task.skippedCount > 0;
}

/// Something worth telling the user, also when no list is on screen.
enum TransferEventKind {
  completed,
  failed,
  connectionLost,

  /// The server is connected again; its transfers continue.
  connectionRestored,
  resumed,

  /// Goes on only once the user signs in, accepts a key or decides.
  needsAttention,

  /// Stopped for lack of space (sent as well as [failed]).
  noSpace,

  /// The checksums did not match (sent as well as [failed]).
  integrityFailed,
}

class TransferEvent {
  const TransferEvent(this.kind, this.task);
  final TransferEventKind kind;
  final TransferTask task;
}
