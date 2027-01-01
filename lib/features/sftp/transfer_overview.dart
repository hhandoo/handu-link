import '../../core/utilities/format.dart';
import '../../domain/entities/entities.dart';
import 'transfer_task.dart';

/// The parts of the transfer list, in the order shown: what is going on or
/// may want the user before what is only waiting or done. Every transfer is
/// in exactly one.
enum TransferSection {
  active('Active'),
  interrupted('Interrupted'),
  paused('Paused'),
  queued('Queued'),
  failed('Failed'),
  completed('Completed'),

  /// Shown only while there are any.
  cancelled('Cancelled');

  const TransferSection(this.label);
  final String label;

  static TransferSection of(TransferTask t) => switch (t.status) {
    TransferStatus.running => active,
    TransferStatus.queued => queued,
    TransferStatus.paused => paused,
    TransferStatus.interrupted => interrupted,
    TransferStatus.failed => failed,
    TransferStatus.completed => completed,
    TransferStatus.cancelled => cancelled,
  };

  static TransferSection? parse(String? name) => values.where((s) => s.name == name).firstOrNull;
}

/// All transfers at a glance: how many are where, how fast it goes and how
/// long it will take.
class TransferOverview {
  TransferOverview(Iterable<TransferTask> tasks) {
    var moved = 0, total = 0, left = 0;
    var known = true;
    for (final t in tasks) {
      _counts.update(TransferSection.of(t), (n) => n + 1, ifAbsent: () => 1);
      if (needsUser(t)) attention++;
      if (t.isRecovering) recovering++;
      if (t.isFinished) continue;
      moved += t.transferredBytes;
      total += t.totalBytes;
      if (t.status != TransferStatus.running) continue;
      rate += t.bytesPerSecond;
      if (t.phase == TransferPhase.scanning || (t.totalBytes == 0 && !t.planned)) known = false;
      left += (t.totalBytes - t.transferredBytes).clamp(0, t.totalBytes);
    }
    progress = total == 0 ? null : (moved / total).clamp(0, 1).toDouble();
    if (known && rate > 0 && left > 0) remaining = Duration(milliseconds: (left / rate * 1000).round());
  }

  final _counts = <TransferSection, int>{};

  /// Waiting for the user: to sign in, to decide, to look at an error.
  int attention = 0;

  /// Interrupted, with the app trying to connect again.
  int recovering = 0;

  /// Bytes per second of all that run.
  double rate = 0;

  /// How much of the unfinished ones is done, as far as their sizes are
  /// known; null when none is.
  late final double? progress;

  /// Until the running ones are done, at the present speed; null when that
  /// cannot be said.
  Duration? remaining;

  int count(TransferSection s) => _counts[s] ?? 0;

  int get running => count(TransferSection.active);
  int get waiting => count(TransferSection.queued);
  int get failed => count(TransferSection.failed);

  /// Interrupted ones nobody is reconnecting.
  int get stopped => count(TransferSection.interrupted) - recovering;

  /// Waiting, running, paused or interrupted.
  int get unfinished => running + waiting + count(TransferSection.paused) + count(TransferSection.interrupted);

  /// What is shown changes by itself with time: speeds, a countdown.
  bool get isTicking => running > 0 || recovering > 0;

  /// "2 running, 3 waiting, 1 reconnecting"; of finished ones only when
  /// nothing else is left.
  String get headline {
    final paused = count(TransferSection.paused);
    final parts = [
      if (running > 0) '${formatCount(running)} running',
      if (waiting > 0) '${formatCount(waiting)} waiting',
      if (recovering > 0) '${formatCount(recovering)} reconnecting',
      if (paused > 0) '${formatCount(paused)} paused',
      if (stopped > 0) '${formatCount(stopped)} interrupted',
    ];
    if (parts.isEmpty) return results;
    return parts.join(', ');
  }

  /// "12 completed, 1 failed".
  String get results => [
    for (final s in [TransferSection.completed, TransferSection.failed, TransferSection.cancelled])
      if (count(s) > 0) '${formatCount(count(s))} ${s.label.toLowerCase()}',
  ].join(', ');

  /// "1 needs you", or null.
  String? get attentionText =>
      attention == 0 ? null : '${formatCount(attention)} ${attention == 1 ? 'needs' : 'need'} you';

  /// Nothing goes on with [t] until the user does something.
  static bool needsUser(TransferTask t) =>
      t.phase == TransferPhase.needsDecision ||
      t.phase == TransferPhase.needsAttention ||
      (t.status == TransferStatus.failed && t.failure?.kind == TransferFailureKind.sourceChanged);
}

/// The words for a transfer, the same wherever one is shown.
extension TransferTexts on TransferTask {
  bool get isUpload => direction == TransferDirection.upload;

  /// "to web-1" or "from web-1".
  String get serverText => '${isUpload ? 'to' : 'from'} ${printable(server.label)}';

  String get shownName => printable(name);

  /// "6.5 GB of 10 GB"; empty while the size is not known.
  String get amountText =>
      totalBytes == 0 && transferredBytes == 0 ? '' : '${formatBytes(transferredBytes)} of ${formatBytes(totalBytes)}';

  /// "12 of 1,501 files", for a folder that has been listed.
  String? get filesText => !isDirectory || filesTotal == 0
      ? null
      : '${formatCount(filesDone)} of ${formatCount(filesTotal)} ${filesTotal == 1 ? 'file' : 'files'}';

  String get percentText => totalBytes == 0 ? '' : '${(progress * 100).floor()}%';

  /// "2m 10s left"; null when that cannot be said.
  String? get remainingText {
    final left = remaining;
    if (left == null) return null;
    return '${formatDuration(left < const Duration(seconds: 1) ? const Duration(seconds: 1) : left)} left';
  }

  /// Bytes in partial files that could still be continued; for a folder
  /// whose files are not loaded yet, all that arrived.
  int get partialBytes {
    if (status == TransferStatus.completed) return 0;
    // Written straight into the destination: nothing can go on from there.
    if (writesInPlace) return 0;
    if (!isDirectory || !filesLoaded) return transferredBytes;
    return files.fold(0, (n, f) => f.mayHavePartial ? n + f.transferred : n);
  }

  /// A single file that is written straight into the one at its destination,
  /// which is incomplete until it is done.
  bool get writesInPlace => !isDirectory && (files.firstOrNull?.inPlace ?? false);

  /// What is going on, in one plain line: "Connection lost at 6.5 GB of
  /// 10 GB. Reconnecting in 5 s (try 2 of 8)."
  String statusText({DateTime? now}) {
    final amount = amountText;
    final at = transferredBytes > 0 ? ' at $amount' : '';
    switch (status) {
      case TransferStatus.queued:
        if (transferredBytes > 0) return 'Waiting, continues$at';
        return amount.isEmpty ? 'Waiting for its turn' : 'Waiting, ${formatBytes(totalBytes)}';
      case TransferStatus.running:
        return switch (phase) {
          TransferPhase.none => 'Starting',
          TransferPhase.scanning =>
            files.length > 1 ? 'Listing the folder, ${formatCount(files.length)} items so far' : 'Listing the folder',
          TransferPhase.validating => 'Checking what has arrived already',
          TransferPhase.resuming => 'Continuing$at',
          TransferPhase.verifying => 'Comparing checksums',
          TransferPhase.finishing => 'Finishing',
          _ => [
            if (bytesPerSecond > 0 || meter.active < const Duration(seconds: 3))
              isUpload ? 'Uploading' : 'Downloading'
            else
              'Waiting for data',
            if (amount.isNotEmpty) amount,
            ?filesText,
          ].join(', '),
        };
      case TransferStatus.paused:
        if (phase == TransferPhase.needsDecision) return error ?? phase.label;
        final paused = amount.isEmpty ? 'Paused' : 'Paused at $amount';
        return error == null ? paused : '$paused. ${_sentence(error!)}';
      case TransferStatus.interrupted:
        return _interruptedText(at, now ?? DateTime.now());
      case TransferStatus.completed:
        final skipped = skippedNote;
        return ['Completed', formatBytes(totalBytes), if (isDirectory) plural(filesTotal, 'file'), ?skipped].join(', ');
      case TransferStatus.failed:
        final why = _sentence(error ?? 'It failed');
        return partialBytes > 0 ? '$why ${formatBytes(partialBytes)} kept.' : why;
      case TransferStatus.cancelled:
        return partialBytes > 0 && !discardPending ? 'Cancelled$at, partial copy kept' : 'Cancelled';
    }
  }

  String _interruptedText(String at, DateTime now) {
    final kind = failure?.kind;
    if (!isRecovering) {
      return switch (kind) {
        TransferFailureKind.appClosed => 'The app was closed$at.',
        TransferFailureKind.disconnected => 'You disconnected$at.',
        TransferFailureKind.connectionLost when phase != TransferPhase.needsAttention => 'Connection lost$at.',
        null => 'Interrupted$at.',
        _ => at.isEmpty ? _sentence(error!) : '${_sentence(error!)} Stopped$at.',
      };
    }
    final lead = kind == TransferFailureKind.connectionLost ? 'Connection lost$at.' : 'Stopped$at.';
    final attempt = reconnectAttempt > 0 ? ' (try $reconnectAttempt of $reconnectAttempts)' : '';
    final step = switch (phase) {
      TransferPhase.authenticating => 'Signing in',
      TransferPhase.restoringSftp => 'Opening the file session',
      _ => 'Reconnecting',
    };
    final wait = retryAt?.difference(now);
    if (phase == TransferPhase.waitingToReconnect && wait != null && wait > Duration.zero) {
      return '$lead Reconnecting in ${formatDuration(Duration(seconds: (wait.inMilliseconds / 1000).ceil()))}$attempt.';
    }
    return '$lead $step$attempt.';
  }

  /// How the finished copy was checked; null when it was not.
  String? get verificationText => switch (verification) {
    TransferVerification.none => null,
    TransferVerification.size => 'The size matches the source',
    TransferVerification.sha256 => 'The SHA-256 checksum matches the source',
    TransferVerification.sizeOnly => 'The size matches; the server could not give a SHA-256 checksum',
  };
}

String _sentence(String text) => RegExp(r'[.!?…]$').hasMatch(text.trimRight()) ? text.trimRight() : '$text.';

/// The state of one file of a folder, in words.
String transferFileText(TransferFile f, {required bool running}) => switch (f.status) {
  TransferFileStatus.pending => 'Waiting',
  TransferFileStatus.active => running ? 'Copying' : 'Partly copied',
  TransferFileStatus.finishing => 'Finishing',
  TransferFileStatus.done => 'Copied',
  TransferFileStatus.failed => 'Failed: ${f.note ?? 'unknown error'}',
  TransferFileStatus.skipped => 'Left out: ${f.note ?? 'not copied'}',
  TransferFileStatus.conflict => 'Already there, waiting for your decision',
};
