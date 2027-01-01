import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/providers.dart';
import '../../../app/theme/app_theme.dart';
import '../../../core/errors/app_exception.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/app_select.dart';
import '../../../shared/widgets/common.dart';
import '../../../shared/widgets/responsive.dart';
import '../../ssh/ssh_connection.dart';
import '../file_source.dart';
import '../folder_compare.dart';
import '../folder_sync.dart';
import '../folder_walk.dart';
import '../sync_plan.dart';
import '../transfer_task.dart';
import 'text_diff_dialog.dart';
import 'transfer_conflicts.dart' show thisDevice;

/// The two folders to compare.
class CompareRequest {
  const CompareRequest({
    required this.local,
    required this.localRoot,
    required this.remote,
    required this.remoteRoot,
    required this.connection,
    this.where,
  });
  final FileSource local;
  final String localRoot;
  final RemoteFileSource remote;
  final String remoteRoot;
  final SshConnection connection;

  /// The server's name.
  final String? where;
}

/// Compares two folders, shows what a synchronisation would do and, once the
/// user agrees, its progress. One that is under way, or that ended with
/// something to report, is shown first. Closing it stops a comparison but
/// not a synchronisation.
Future<void> showFolderCompare(BuildContext context, CompareRequest request) =>
    showAppDialog<void>(context, (_) => FolderCompareDialog(request: request));

/// "Synchronised: 3 files copied, 1 item deleted."
String syncSummary(SyncProgress p) {
  final left = p.total - p.done;
  return [
    p.stopped
        ? 'Synchronising was stopped'
        : left > 0
        ? 'Not everything was synchronised'
        : 'Synchronised',
    ': ${plural(p.copied, 'file')} copied',
    if (p.deleted > 0) ', ${plural(p.deleted, 'item')} deleted',
    if (p.failed > 0) ', ${p.failed} failed',
    if (left > 0) ', $left not done',
    '.',
  ].join();
}

enum _View { comparing, differences, plan, sync }

class FolderCompareDialog extends ConsumerStatefulWidget {
  const FolderCompareDialog({super.key, required this.request});
  final CompareRequest request;

  @override
  ConsumerState<FolderCompareDialog> createState() => _FolderCompareDialogState();
}

class _FolderCompareDialogState extends ConsumerState<FolderCompareDialog> {
  late _View _view;
  var _cancel = SizeCancellation();
  AppException? _error;
  String _progress = '';
  final _sinceShown = Stopwatch()..start();

  FolderComparison? _comparison;
  Map<DifferenceKind, int> _counts = const {};
  DifferenceKind? _filter;
  Set<String> _chosen = {};
  bool _checking = false;

  SyncDirection _direction = SyncDirection.upload;
  bool _mirror = false;
  SyncPlan? _plan;
  Set<SyncAction> _selected = {};

  CompareRequest get _request => widget.request;

  @override
  void initState() {
    super.initState();
    final last = ref.read(folderSyncProvider);
    if (last != null && (last.running || last.failed > 0 || last.notDeleted != null)) {
      _view = _View.sync;
    } else {
      _view = _View.comparing;
      unawaited(_compare());
    }
  }

  @override
  void dispose() {
    _cancel.cancel();
    super.dispose();
  }

  void _show(String progress) {
    if (!mounted || _sinceShown.elapsed < const Duration(milliseconds: 100)) return;
    _sinceShown.reset();
    setState(() => _progress = progress);
  }

  Future<void> _compare() async {
    _cancel.cancel();
    final cancel = _cancel = SizeCancellation();
    setState(() {
      _view = _View.comparing;
      _error = null;
      _progress = '';
      _checking = false;
    });
    try {
      final c = await compareFolders(
        local: _request.local,
        localRoot: _request.localRoot,
        remote: _request.remote,
        remoteRoot: _request.remoteRoot,
        cancellation: cancel,
        onProgress: (p) => _show('${plural(p.here, 'item')} on $thisDevice, ${plural(p.server, 'item')} on the server'),
      );
      if (!mounted || c == null || !identical(cancel, _cancel)) return;
      setState(() {
        _take(c);
        _chosen = {for (final d in c.differences) d.path};
        _filter = null;
        _view = _View.differences;
      });
    } on Object catch (e) {
      if (mounted && identical(cancel, _cancel)) setState(() => _error = AppException.from(e));
    }
  }

  void _take(FolderComparison c) {
    _comparison = c;
    _counts = {
      for (final kind in DifferenceKind.values)
        if (c.differences.where((d) => d.kind == kind).length case final n when n > 0) kind: n,
    };
  }

  Future<void> _compareContents() async {
    final before = _comparison!;
    final cancel = _cancel = SizeCancellation();
    setState(() {
      _checking = true;
      _progress = '';
    });
    final queue = ref.read(transferQueueProvider);
    try {
      final may = await queue.connections?.mayRunCommands(TransferTask.serverOf(_request.connection)) ?? true;
      final c = await compareContents(
        before,
        connection: _request.connection,
        mayRunCommands: may,
        cancellation: cancel,
        onProgress: (done, total) => _show('Comparing contents: $done of ${plural(total, 'file')}'),
      );
      if (!mounted || !identical(cancel, _cancel)) return;
      setState(() {
        _checking = false;
        if (c == null) return;
        _take(c);
        _chosen = {
          ..._chosen,
          for (final d in c.differences)
            if (d.kind == DifferenceKind.otherContent) d.path,
        };
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _checking = false);
      showError(context, e, title: 'Could not compare the contents');
    }
  }

  /// Each plan begins without deletions; with [mirror] changed, the copies
  /// stay ticked as they are.
  void _makePlan({bool? mirror}) {
    final before = mirror == null ? null : {for (final a in _selected) a.path};
    final plan = SyncPlan.of(_comparison!, _direction, chosen: _chosen, mirror: mirror ?? false);
    setState(() {
      _mirror = mirror ?? false;
      _plan = plan;
      _selected = before == null
          ? plan.usual
          : {
              for (final a in plan.copies)
                if (before.contains(a.path)) a,
              ...plan.deletions,
            };
      _view = _View.plan;
    });
  }

  String get _destination => _direction == SyncDirection.upload ? 'the server' : thisDevice;

  Future<void> _synchronise() async {
    final plan = _plan!;
    final selected = _selected;
    final syncs = ref.read(folderSyncProvider.notifier);
    if (syncs.isRunning) return showInfo(context, 'Wait for the current synchronisation, or stop it.');
    final deletions = plan.totals(selected).deletions;
    if (deletions > 0) {
      final ok = await confirmDialog(
        context,
        title: 'Delete ${plural(deletions, 'item')} on $_destination?',
        message:
            '${plural(deletions, 'item')} that ${deletions == 1 ? 'is' : 'are'} only on $_destination '
            'will be deleted there permanently, after everything else was copied. '
            'If any copy fails, nothing is deleted.',
        confirmLabel: 'Synchronise and delete $deletions',
        destructive: true,
      );
      if (!ok || !mounted) return;
    }
    setState(() => _view = _View.sync);
    try {
      await syncs.start(
        plan: plan,
        selected: selected,
        local: _request.local,
        remote: _request.remote,
        connection: _request.connection,
        confirmedDeletions: deletions,
        where: _request.where,
      );
    } on Object catch (e) {
      if (!mounted) return;
      showError(context, e, title: 'Could not synchronise');
      setState(() => _view = _View.plan);
    }
  }

  void _compareAgain() {
    ref.read(folderSyncProvider.notifier).dismiss();
    unawaited(_compare());
  }

  void _close() {
    // Read by the user now: not shown again the next time.
    if (_view == _View.sync) ref.read(folderSyncProvider.notifier).dismiss();
    Navigator.of(context).pop();
  }

  // -------------------------------------------------------------- the views

  @override
  Widget build(BuildContext context) {
    final sync = ref.watch(folderSyncProvider);
    final (title, child, actions) = switch (_view) {
      _View.comparing => ('Compare folders', _comparing(context), _comparingActions()),
      _View.differences => ('Compare folders', _differences(context), _differenceActions()),
      _View.plan => ('Synchronise: ${_direction.label.toLowerCase()}', _planned(context), _planActions()),
      _View.sync => ('Synchronise folders', _syncing(context, sync), _syncActions(sync)),
    };
    final running = _view == _View.sync && sync != null;
    return AppDialog(
      title: title,
      subtitle:
          'On $thisDevice: ${printable(running ? sync.localRoot : _request.localRoot)}\n'
          'On the server: ${printable(running ? sync.remoteRoot : _request.remoteRoot)}',
      icon: LucideIcons.folderSync,
      width: 900,
      actions: actions,
      child: child,
    );
  }

  double _listHeight(BuildContext context) => (MediaQuery.sizeOf(context).height * 0.42).clamp(160, 520);

  Widget _busy(String text) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      Semantics(liveRegion: true, child: Text(text).small().muted()),
      const SizedBox(height: Space.sm),
      const LinearProgressIndicator(minHeight: 2),
    ],
  );

  Widget _comparing(BuildContext context) => switch (_error) {
    final e? => ErrorPanel(message: e.message, hint: e.hint, onRetry: () => unawaited(_compare())),
    null => _busy(_progress.isEmpty ? 'Reading both folders…' : 'Reading both folders: $_progress'),
  };

  List<Widget> _comparingActions() => [
    OutlineButton(onPressed: _close, child: Text(_error == null ? 'Cancel' : 'Close')),
  ];

  Widget _differences(BuildContext context) {
    final c = _comparison!;
    final shown = [
      for (final d in c.differences)
        if (_filter == null || d.kind == _filter) d,
    ];
    final alike = plural(c.same.length, 'file');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          liveRegion: true,
          child: Text(
            c.differences.isEmpty
                ? 'No differences: $alike the same.'
                : '${plural(c.differences.length, 'difference')}, $alike the same.',
          ).small().medium(),
        ),
        const Text(
          'Files of the same size count as the same when their times are within '
          '${FolderComparison.timeTolerance} seconds, as SFTP only keeps whole seconds.',
        ).xSmall().muted(),
        ..._notices(c),
        if (_checking) ...[
          const SizedBox(height: Space.md),
          _busy(_progress.isEmpty ? 'Comparing contents…' : _progress),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: GhostButton(
              size: ButtonSize.small,
              onPressed: () {
                _cancel.cancel();
                setState(() => _checking = false);
              },
              child: const Text('Stop'),
            ),
          ),
        ],
        if (c.differences.isNotEmpty) ...[
          const SizedBox(height: Space.sm),
          ChoiceStrip<DifferenceKind?>(
            options: [null, ..._counts.keys],
            selected: _filter,
            label: (k) => k == null ? 'All ${c.differences.length}' : '${k.label} ${_counts[k]}',
            onSelect: (k) => setState(() => _filter = k),
          ),
          _list(context, count: shown.length, item: (i) => _differenceRow(context, shown[i])),
          Wrap(
            spacing: Space.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              GhostButton(
                size: ButtonSize.small,
                onPressed: () => setState(() => _chosen = {..._chosen, for (final d in shown) d.path}),
                child: const Text('Select all shown'),
              ),
              GhostButton(
                size: ButtonSize.small,
                onPressed: () => setState(() => _chosen = _chosen.difference({for (final d in shown) d.path})),
                child: const Text('Select none shown'),
              ),
              Text('${_chosen.length} selected').xSmall().muted(),
            ],
          ),
          const SizedBox(height: Space.sm),
          LabeledField(
            label: 'Direction',
            child: AppSelect<SyncDirection>(
              value: _direction,
              options: SyncDirection.values,
              label: (d) => d.label,
              onChanged: (d) => setState(() => _direction = d ?? _direction),
            ),
          ),
        ],
      ],
    );
  }

  List<Widget> _notices(FolderComparison c) {
    Widget notice(NoticeTone tone, String message, String hint, {List<String>? all}) => Padding(
      padding: const EdgeInsets.only(top: Space.sm),
      child: NoticePanel(
        tone: tone,
        message: message,
        hint: hint,
        action: all == null
            ? null
            : GhostButton(
                size: ButtonSize.small,
                onPressed: () => unawaited(_showLines(message, all)),
                child: const Text('Show'),
              ),
      ),
    );

    final unreadable = [
      for (final f in c.unreadableHere) '${printable(f)}: on $thisDevice',
      for (final f in c.unreadableServer) '${printable(f)}: on the server',
    ];
    final content = c.content;
    return [
      if (unreadable.isNotEmpty)
        notice(
          NoticeTone.warning,
          '${plural(unreadable.length, 'folder')} could not be read.',
          'What is in them is not compared, and nothing can be deleted by a synchronisation.',
          all: unreadable,
        ),
      if (c.leftOut.isNotEmpty)
        notice(
          NoticeTone.info,
          '${plural(c.leftOut.length, 'item')} left out.',
          'Links are not followed, and some names cannot be used on both sides.',
          all: [
            for (final l in c.leftOut) '${printable(l.path)} on ${l.onServer ? 'the server' : thisDevice}: ${l.reason}',
          ],
        ),
      if (content != null)
        notice(
          content.different > 0 || content.unavailable > 0 ? NoticeTone.warning : NoticeTone.info,
          [
            'SHA-256: ${plural(content.same, 'file')} equal, ${content.different} different',
            if (content.unavailable > 0) ', ${content.unavailable} not available',
            '.',
          ].join(),
          content.unavailable == 0
              ? 'Only files that looked the same were compared this way.'
              : 'For those without a checksum, only size and time were compared: ${content.reason}.',
        ),
    ];
  }

  Future<void> _showLines(String title, List<String> lines) => showAppDialog<void>(
    context,
    (context) => AppDialog(
      title: title,
      width: 640,
      actions: [PrimaryButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close'))],
      child: SizedBox(
        height: math.min(MediaQuery.sizeOf(context).height * 0.5, lines.length * 48 + 8),
        child: ListView.builder(
          itemCount: lines.length,
          itemBuilder: (_, i) => Padding(
            padding: const EdgeInsets.symmetric(vertical: Space.xs),
            child: Text(lines[i]).small(),
          ),
        ),
      ),
    ),
  );

  Widget _list(BuildContext context, {required int count, required Widget Function(int i) item}) {
    final theme = Theme.of(context);
    return Container(
      height: math.min(_listHeight(context), math.max(count, 1) * 64 + 2),
      margin: const EdgeInsets.symmetric(vertical: Space.sm),
      decoration: BoxDecoration(
        border: Border.all(color: theme.colorScheme.border),
        borderRadius: BorderRadius.circular(theme.radiusMd),
      ),
      child: ListView.builder(itemCount: count, itemBuilder: (_, i) => item(i)),
    );
  }

  List<Widget> _differenceActions() => [
    OutlineButton(onPressed: _close, child: const Text('Close')),
    OutlineButton(onPressed: () => unawaited(_compare()), child: const Text('Compare again')),
    if (_comparison!.same.isNotEmpty && _comparison!.content == null)
      Tooltip(
        tooltip: (_) => const TooltipContainer(
          child: Text('Reads all files that look the same on both sides and compares their SHA-256'),
        ),
        child: OutlineButton(
          onPressed: _checking ? null : () => unawaited(_compareContents()),
          child: const Text('Compare contents'),
        ),
      ),
    if (_comparison!.differences.isNotEmpty)
      PrimaryButton(onPressed: _checking || _chosen.isEmpty ? null : _makePlan, child: const Text('Show plan')),
  ];

  static String _side(SideEntry? e) {
    if (e == null) return 'missing';
    if (e.isDirectory) return 'folder';
    final time = e.time;
    return [
      formatBytes(e.size),
      if (time != null) '${formatDateTime(time)}:${time.second.toString().padLeft(2, '0')}',
    ].join(', ');
  }

  void _chooseDifference(FolderDifference d) => setState(() {
    final on = !_chosen.contains(d.path);
    _chosen = {..._chosen};
    // A folder stands for what is in it.
    for (final o in _comparison!.differences) {
      if (o.path != d.path && !(d.isDirectory && o.path.startsWith('${d.path}/'))) continue;
      on ? _chosen.add(o.path) : _chosen.remove(o.path);
    }
  });

  Widget _differenceRow(BuildContext context, FolderDifference d) {
    final onBoth = d.here != null && d.there != null;
    final files = onBoth && !d.here!.isDirectory && !d.there!.isDirectory;
    return _CheckRow(
      checked: _chosen.contains(d.path),
      icon: d.isDirectory ? LucideIcons.folder : LucideIcons.file,
      title: printable(d.path),
      detail: onBoth
          ? '${d.kind.label}. Here ${_side(d.here)}; server ${_side(d.there)}'
          : '${d.kind.label}. ${_side(d.here ?? d.there)}',
      onToggle: () => _chooseDifference(d),
      trailing: files
          ? IconAction(
              icon: LucideIcons.fileDiff,
              tooltip: 'Show the differences in ${printable(d.path)}',
              onPressed: () => unawaited(
                showTextDiff(
                  context,
                  local: _request.local,
                  localPath: _comparison!.localPath(d.path),
                  remote: _request.remote,
                  remotePath: _comparison!.remotePath(d.path),
                ),
              ),
            )
          : null,
    );
  }

  // --------------------------------------------------------------- the plan

  Widget _planned(BuildContext context) {
    final plan = _plan!;
    final t = plan.totals(_selected);
    final oneWay = _direction != SyncDirection.both;
    final refusal = SyncPlan.mirrorRefusal(plan.comparison, _direction);
    final older = plan.copies.where((a) => a.replacesNewer).length;
    final items = <Object>[
      if (plan.copies.isNotEmpty) 'Copy',
      ...plan.copies,
      if (plan.deletions.isNotEmpty) 'Delete on $_destination',
      ...plan.deletions,
      if (plan.undecided.isNotEmpty) 'Skipped, as it cannot be decided',
      ...plan.undecided,
    ];
    final extra = plan.deletions.length + plan.leftAlone;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          liveRegion: true,
          child: Text(
            [
              if (t.uploads > 0) plural(t.uploads, 'upload'),
              if (t.downloads > 0) plural(t.downloads, 'download'),
              if (t.replaced > 0) '${plural(t.replaced, 'file')} replaced',
              if (t.folders > 0) plural(t.folders, 'new folder'),
              if (t.uploads + t.downloads > 0) '${formatBytes(t.bytes)} to copy',
              if (t.deletions > 0) '${plural(t.deletions, 'item')} deleted (${formatBytes(t.deletedBytes)})',
              if (_selected.isEmpty) 'Nothing to do',
            ].join(', '),
          ).small().medium(),
        ),
        const Text('Nothing has been changed yet.').xSmall().muted(),
        if (older > 0)
          Padding(
            padding: const EdgeInsets.only(top: Space.sm),
            child: NoticePanel(
              tone: NoticeTone.warning,
              message: '${plural(older, 'file')} on $_destination ${older == 1 ? 'is' : 'are'} newer.',
              hint: 'Tick them below only if the older ones are to replace them.',
            ),
          ),
        if (oneWay && extra > 0) ...[
          const SizedBox(height: Space.md),
          ToggleSemantics(
            child: Checkbox(
              state: _mirror && refusal == null ? CheckboxState.checked : CheckboxState.unchecked,
              onChanged: refusal != null ? null : (s) => _makePlan(mirror: s == CheckboxState.checked),
              trailing: Flexible(child: Text('Also delete what is only on $_destination').small()),
            ),
          ),
          Text(refusal ?? '${plural(extra, 'item')} only there; without this they stay.').xSmall().muted(),
        ],
        if (items.isNotEmpty) _list(context, count: items.length, item: (i) => _planRow(context, plan, items[i])),
      ],
    );
  }

  Widget _planRow(BuildContext context, SyncPlan plan, Object item) => switch (item) {
    final SyncAction a => _CheckRow(
      checked: _selected.contains(a),
      icon: a.isDeletion
          ? LucideIcons.trash2
          : a.isDirectory
          ? LucideIcons.folderPlus
          : a.onServer
          ? LucideIcons.arrowUp
          : LucideIcons.arrowDown,
      title: printable(a.path),
      detail: _describe(a),
      onToggle: () => setState(() => _selected = plan.toggled(_selected, a, on: !_selected.contains(a))),
    ),
    (:final String path, :final String reason) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
      child: Text('${printable(path)}: $reason').small(),
    ),
    _ => SectionLabel('$item', padding: const EdgeInsets.fromLTRB(Space.md, Space.md, Space.md, Space.xs)),
  };

  static String _describe(SyncAction a) {
    final to = a.onServer ? 'the server' : thisDevice;
    return switch (a.kind) {
      SyncActionKind.makeFolder => 'Make the folder on $to',
      SyncActionKind.create => '${a.onServer ? 'Upload' : 'Download'} ${formatBytes(a.bytes)}',
      SyncActionKind.replace =>
        '${a.onServer ? 'Upload' : 'Download'} ${formatBytes(a.bytes)}, replaces '
            '${a.replacesNewer ? 'a newer file' : 'the one'} on $to (${_side(a.target)})',
      SyncActionKind.delete => a.isDirectory ? 'Delete the empty folder' : 'Delete ${formatBytes(a.bytes)}',
    };
  }

  List<Widget> _planActions() {
    final deletes = _plan!.totals(_selected).deletions > 0;
    void go() => unawaited(_synchronise());
    return [
      OutlineButton(onPressed: () => setState(() => _view = _View.differences), child: const Text('Back')),
      if (deletes)
        DestructiveButton(onPressed: go, child: const Text('Synchronise…'))
      else
        PrimaryButton(onPressed: _selected.isEmpty ? null : go, child: const Text('Synchronise')),
    ];
  }

  // ------------------------------------------------------- the synchronising

  Widget _syncing(BuildContext context, SyncProgress? p) {
    if (p == null) return _busy('Starting…');
    if (p.running) {
      final step = p.stopping ? 'Stopping…' : (p.deleting ? 'Deleting' : 'Copying');
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(liveRegion: true, child: Text('$step: ${p.done} of ${p.total} done').small().medium()),
          const SizedBox(height: Space.sm),
          LinearProgressIndicator(minHeight: 4, value: p.total == 0 ? 0 : p.done / p.total),
          const SizedBox(height: Space.sm),
          Text(
            p.current == null ? '' : printable(p.current!),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ).xSmall().muted(),
          const SizedBox(height: Space.sm),
          const Text('Copies are in the transfer list as well. You can close this; it goes on.').xSmall().muted(),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(liveRegion: true, child: Text(syncSummary(p)).small().medium()),
        if (p.notDeleted case final reason?) ...[
          const SizedBox(height: Space.sm),
          NoticePanel(tone: NoticeTone.warning, message: reason),
        ],
        if (p.failures.isNotEmpty) ...[
          _list(
            context,
            count: p.failures.length,
            item: (i) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(printable(p.failures[i].path)).small().medium(),
                  Text(p.failures[i].message).xSmall().muted(),
                ],
              ),
            ),
          ),
          if (p.failed > p.failures.length) Text('and ${p.failed - p.failures.length} more').xSmall().muted(),
        ],
      ],
    );
  }

  List<Widget> _syncActions(SyncProgress? p) => p == null || p.running
      ? [
          OutlineButton(
            onPressed: p == null || p.stopping ? null : () => ref.read(folderSyncProvider.notifier).stop(),
            child: const Text('Stop'),
          ),
          PrimaryButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
        ]
      : [
          OutlineButton(onPressed: _compareAgain, child: const Text('Compare again')),
          PrimaryButton(onPressed: _close, child: const Text('Close')),
        ];
}

/// An item that can be ticked, with what it is about under its name.
class _CheckRow extends StatelessWidget {
  const _CheckRow({
    required this.checked,
    required this.icon,
    required this.title,
    required this.detail,
    required this.onToggle,
    this.trailing,
  });
  final bool checked;
  final IconData icon;
  final String title;
  final String detail;
  final VoidCallback onToggle;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      children: [
        Expanded(
          child: PressableRow(
            checked: checked,
            label: '$title. $detail',
            onPressed: onToggle,
            builder: (context, state) => Container(
              constraints: BoxConstraints(minHeight: Layout.isTouch(context) ? Targets.minTouch : 0),
              padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
              color: state.highlight ? cs.muted.withValues(alpha: 0.5) : null,
              child: Row(
                children: [
                  Icon(
                    checked ? LucideIcons.squareCheck : LucideIcons.square,
                    size: 16,
                    color: checked ? AppTheme.accentText(context) : cs.mutedForeground,
                  ),
                  const SizedBox(width: Space.md),
                  Icon(icon, size: 16, color: cs.mutedForeground),
                  const SizedBox(width: Space.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [Text(title).small(), Text(detail).xSmall().muted()],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        ?trailing,
      ],
    );
  }
}
