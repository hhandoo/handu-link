import 'dart:async';

import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/platform/platform_info.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../transfer_overview.dart';
import '../transfer_queue.dart';
import 'open_local.dart';
import 'transfer_conflicts.dart';

/// Something the user can do with a transfer.
class TransferAction {
  const TransferAction(this.label, this.icon, this.run);

  /// Ends with an ellipsis when a question follows.
  final String label;
  final IconData icon;
  final VoidCallback run;
}

/// What can be done with a transfer in the state it is in, and only that.
class TransferActions {
  TransferActions(this.context, this.queue, this.task);
  final BuildContext context;
  final TransferQueue queue;
  final TransferTask task;

  bool get _isLocalCopy =>
      canOpenLocalFiles && task.status == TransferStatus.completed && task.direction == TransferDirection.download;

  /// What a transfer that waits for the user needs, as a button with words;
  /// null for one that does not.
  TransferAction? get needed {
    final t = task;
    if (!TransferOverview.needsUser(t)) return null;
    if (t.phase == TransferPhase.needsDecision) {
      return TransferAction('Decide…', LucideIcons.filePen, () => unawaited(decide()));
    }
    if (t.failure?.kind == TransferFailureKind.sourceChanged) {
      return TransferAction('Decide…', LucideIcons.filePen, () => unawaited(sourceChanged()));
    }
    if (!queue.canResume(t)) return null;
    return switch (t.failure?.kind) {
      TransferFailureKind.signInNeeded ||
      TransferFailureKind.authentication => TransferAction('Sign in…', LucideIcons.keyRound, () => queue.resume(t)),
      TransferFailureKind.hostKey => TransferAction('Check key…', LucideIcons.fingerprint, () => queue.resume(t)),
      TransferFailureKind.serverChanged => TransferAction(
        'Continue…',
        LucideIcons.play,
        () => unawaited(_acceptServer()),
      ),
      _ => TransferAction('Resume', LucideIcons.play, () => queue.resume(t)),
    };
  }

  /// The one thing most likely wanted next, for an icon on the row; null
  /// when [needed] is it, or there is nothing.
  TransferAction? get primary {
    final t = task;
    if (needed != null) return null;
    if (t.isActive) return pause;
    if (queue.canResume(t)) return resume;
    if (queue.canRetry(t)) return retry;
    if (_isLocalCopy && !t.isDirectory) {
      return TransferAction('Open file', LucideIcons.squareArrowOutUpRight, () {
        unawaited(_withDestination((path) => openLocal(context, path)));
      });
    }
    return null;
  }

  /// The other icon of a row: ending it, or finding what it made.
  TransferAction? get secondary {
    if (!task.isFinished) return cancel;
    if (_isLocalCopy) return openFolder;
    return remove;
  }

  TransferAction get pause => TransferAction('Pause', LucideIcons.pause, () => unawaited(queue.pause(task)));

  TransferAction get resume =>
      TransferAction(task.isRecovering ? 'Reconnect now' : 'Resume', LucideIcons.play, () => queue.resume(task));

  TransferAction get retry => TransferAction(
    task.failure?.needsRestart ?? false ? 'Restart' : 'Retry',
    LucideIcons.rotateCw,
    () => queue.retry(task),
  );

  TransferAction get cancel => TransferAction('Cancel', LucideIcons.x, () => unawaited(askCancel()));

  TransferAction get remove => TransferAction('Remove from the list', LucideIcons.trash2, () => unawaited(askRemove()));

  TransferAction get openFolder => TransferAction('Open folder', LucideIcons.folderOpen, () {
    unawaited(openLocal(context, task.isDirectory ? task.localPath : p.dirname(task.localPath)));
  });

  /// Where the copy really is: after a restart that is with the files, which
  /// are loaded when asked for.
  Future<void> _withDestination(Future<void> Function(String path) body) async {
    await queue.loadFiles(task);
    if (context.mounted) await body(task.destination);
  }

  /// Everything, for the menu of a row.
  List<MenuItem> menu() {
    final t = task;
    MenuButton item(TransferAction a) =>
        MenuButton(leading: Icon(a.icon, size: 14), onPressed: (_) => a.run(), child: Text(a.label));
    final waiting = t.status == TransferStatus.queued ? queue.waiting : const <TransferTask>[];
    final place = waiting.indexOf(t);
    return [
      if (needed case final a?) item(a),
      if (primary case final a?) item(a),
      // Also stops the attempts to connect again.
      if (t.isRecovering) item(pause),
      if (_isLocalCopy) item(openFolder),
      if (!t.isFinished) item(cancel),
      if (_canRestart)
        item(TransferAction('Restart from the beginning…', LucideIcons.listRestart, () => unawaited(askRestart()))),
      if (place > 0) ...[
        const MenuDivider(),
        item(TransferAction('Move to the top', LucideIcons.arrowUpToLine, () => queue.move(t, 0))),
        item(TransferAction('Move up', LucideIcons.arrowUp, () => queue.move(t, place - 1))),
      ],
      if (place >= 0 && place < waiting.length - 1) ...[
        if (place == 0) const MenuDivider(),
        item(TransferAction('Move down', LucideIcons.arrowDown, () => queue.move(t, place + 1))),
      ],
      if (!t.isFinished && t.status != TransferStatus.running)
        MenuButton(
          leading: const Icon(LucideIcons.signalHigh, size: 14),
          subMenu: [
            for (final v in TransferPriority.values.reversed)
              MenuButton(
                trailing: v == t.priority ? const Icon(LucideIcons.check, size: 14) : null,
                onPressed: (_) => queue.setPriority(t, v),
                child: Text(v.label),
              ),
          ],
          child: const Text('Priority'),
        ),
      const MenuDivider(),
      item(
        TransferAction('Copy path on this ${_device()}', LucideIcons.copy, () {
          unawaited(
            t.isUpload
                ? copyText(context, t.localPath, 'Path copied')
                : _withDestination((path) => copyText(context, path, 'Path copied')),
          );
        }),
      ),
      item(
        TransferAction('Copy path on the server', LucideIcons.copy, () {
          unawaited(
            t.isUpload
                ? _withDestination((path) => copyText(context, path, 'Path copied'))
                : copyText(context, t.remotePath, 'Path copied'),
          );
        }),
      ),
      if (t.isFinished) ...[const MenuDivider(), item(remove)],
    ];
  }

  static String _device() => PlatformInfo.isAndroid ? 'phone' : 'computer';

  bool get _canRestart {
    final t = task;
    // Nothing has begun yet, or retrying is the same.
    if (t.startedAt == null || (t.isFinished && !queue.canRetry(t) && t.status != TransferStatus.completed)) {
      return false;
    }
    return t.status == TransferStatus.completed ? t.isConnected || t.canReconnect : true;
  }

  // --------------------------------------------------------------- questions

  /// Cancels; when part of a file has arrived, asks whether to keep it.
  Future<void> askCancel() async {
    final t = task;
    await queue.loadFiles(t);
    final partial = t.partialBytes;
    if (!context.mounted || t.isFinished) return;
    if (t.writesInPlace && t.transferredBytes > 0) {
      final ok = await confirmDialog(
        context,
        title: 'Cancel ${t.shownName}?',
        message:
            'It is written straight into the file on the server, which stays incomplete when you cancel now. '
            'Its old content cannot be brought back.',
        confirmLabel: 'Cancel the upload',
        destructive: true,
      );
      return ok ? queue.cancel(t) : null;
    }
    if (partial <= 0) return queue.cancel(t);
    final keep = await showAppDialog<bool>(
      context,
      (ctx) => AppDialog(
        title: 'Cancel ${t.shownName}?',
        width: 460,
        actions: [
          OutlineButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Go back')),
          DestructiveButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('Delete it')),
          PrimaryButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('Keep it')),
        ],
        child: Text(
          '${formatBytes(partial)} of ${t.isDirectory ? 'unfinished files' : formatBytes(t.totalBytes)} '
          '${t.isDirectory ? 'have' : 'has'} arrived ${t.isUpload ? 'on the server' : 'here'}. '
          'Keep the partial copy, so that Retry can continue from there later, or delete it?'
          '${t.isDirectory && t.filesDone > 0 ? '\n\n${plural(t.filesDone, 'finished file')} '
                    '${t.filesDone == 1 ? 'stays' : 'stay'} either way.' : ''}',
        ).small(),
      ),
    );
    if (keep != null) await queue.cancel(t, keepPartial: keep);
  }

  Future<void> askRemove() async {
    // Of a folder, only what is unfinished goes.
    await queue.loadFiles(task);
    if (!context.mounted) return;
    if (task.partialBytes > 0) {
      final ok = await confirmDialog(
        context,
        title: 'Remove ${task.shownName}?',
        message:
            'Its partial copy (${formatBytes(task.partialBytes)}) is deleted as well, as nothing could continue it '
            'any more.',
        confirmLabel: 'Remove',
        destructive: true,
      );
      if (!ok) return;
    }
    await queue.remove(task);
  }

  Future<void> askRestart() async {
    final t = task;
    if (t.transferredBytes > 0) {
      final ok = await confirmDialog(
        context,
        title: 'Copy ${t.shownName} again from the beginning?',
        message: t.status == TransferStatus.completed
            ? 'The finished copy is replaced once the new one is complete.'
            : '${formatBytes(t.transferredBytes)} that arrived already ${t.isDirectory ? 'are' : 'is'} copied again.',
        confirmLabel: 'Restart',
        destructive: t.status != TransferStatus.completed,
      );
      if (!ok) return;
    }
    await queue.restart(t);
  }

  /// The source is not what it was when copying began: what has arrived is
  /// of no use for the new one.
  Future<void> sourceChanged() async {
    final t = task;
    await queue.loadFiles(t);
    if (!context.mounted) return;
    final where = t.isUpload ? 'on this computer' : 'on the server';
    final choice = await showAppDialog<String>(
      context,
      (ctx) => AppDialog(
        title: '${t.shownName} has changed $where',
        icon: LucideIcons.triangleAlert,
        iconColor: StatusColors.text(StatusColors.warning, Theme.of(ctx).brightness),
        width: 520,
        actions: [
          OutlineButton(onPressed: () => Navigator.of(ctx).pop('keep'), child: const Text('Keep the partial copy')),
          DestructiveButton(onPressed: () => Navigator.of(ctx).pop('discard'), child: const Text('Discard it')),
          if (queue.canRetry(t))
            PrimaryButton(onPressed: () => Navigator.of(ctx).pop('restart'), child: const Text('Restart')),
        ],
        child: Text(
          '${_sentence(t.error ?? '')} The ${formatBytes(t.partialBytes)} that arrived belong to the old version, '
          'so the transfer cannot continue from there.\n\n'
          'Restart copies the new version from the beginning. Keeping the partial copy leaves everything as it is '
          'for now. Discarding it ends the transfer and removes it from the list.',
        ).small(),
      ),
    );
    switch (choice) {
      case 'restart':
        await queue.restart(t);
      case 'discard':
        await queue.remove(t);
    }
  }

  static String _sentence(String s) => s.isEmpty || s.endsWith('.') ? s : '$s.';

  Future<void> _acceptServer() async {
    final t = task;
    final ok = await confirmDialog(
      context,
      title: 'Continue on another server?',
      message:
          '${t.error ?? ''}\n\nThe rest of ${t.shownName} would be copied ${t.isUpload ? 'to' : 'from'} that server. '
          'Continue only if it is the same server with a new address or key.',
      confirmLabel: 'Continue',
      destructive: true,
    );
    if (ok) queue.resume(t);
  }

  /// Asks what to do with the files whose destination is taken.
  Future<void> decide() => decideTransferConflicts(context, queue, task);
}
