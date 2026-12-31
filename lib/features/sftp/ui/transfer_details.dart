import 'dart:async';
import 'dart:math' as math;

import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../transfer_overview.dart';
import '../transfer_queue.dart';
import 'transfer_progress.dart';

/// All there is to know about a transfer, below its row.
class TransferDetails extends StatelessWidget {
  const TransferDetails({super.key, required this.task, required this.queue});
  final TransferTask task;
  final TransferQueue queue;

  @override
  Widget build(BuildContext context) {
    final t = task;
    final cs = Theme.of(context).colorScheme;
    final here = t.isUpload ? t.localPath : t.destination;
    final onServer = t.isUpload ? t.destination : t.remotePath;
    final there = '${t.server.label}: $onServer';
    final seconds = t.meter.active.inMilliseconds / 1000;
    final left = t.totalBytes - t.transferredBytes;
    final failure = t.failure;
    final detail = failure?.detail ?? '';
    String when(DateTime? d) => d == null ? '' : formatDateTime(d);
    final facts = <(String, String)>[
      if (failure != null && failure.action.isNotEmpty) ('What to do', failure.action),
      if (t.note case final note? when note.isNotEmpty) ('Note', note),
      if (!t.isFinished && t.totalBytes > 0) ('Remaining', [formatBytes(left), ?t.remainingText].join(', ')),
      if (t.filesText case final files?) ('Files', files),
      if (seconds >= 1 && t.transferredBytes > 0)
        ('Average speed', '${formatRate(t.transferredBytes / seconds)} over ${formatDuration(t.meter.active)}'),
      ('Added', when(t.createdAt)),
      if (t.startedAt != null) ('Started', when(t.startedAt)),
      if (t.finishedAt != null)
        ('Finished', when(t.finishedAt))
      else if (t.startedAt != null)
        ('Last activity', when(t.updatedAt)),
      if (t.retryCount > 0) ('Started again', plural(t.retryCount, 'time')),
      if (t.reconnectAttempt > 0) ('Reconnecting', 'Try ${t.reconnectAttempt} of ${t.reconnectAttempts}'),
      if (t.verificationText case final v?) ('Checked', v),
      if (t.skippedCount > 0) ('Left out', t.skippedDetails()),
    ];
    return Container(
      margin: EdgeInsets.only(
        left: Layout.isPhone(context) ? Space.sm : Space.xl + Space.xs,
        right: Space.sm,
        bottom: Space.sm,
      ),
      padding: const EdgeInsets.all(Space.md),
      decoration: BoxDecoration(
        color: cs.muted.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(Theme.of(context).radiusMd),
        border: Border.all(color: cs.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _Fact(label: 'Source', value: t.isUpload ? here : there, copy: t.isUpload ? here : onServer),
          _Fact(label: 'Destination', value: t.isUpload ? there : here, copy: t.isUpload ? onServer : here),
          for (final (label, value) in facts) _Fact(label: label, value: value),
          if (detail.isNotEmpty) _Fact(label: 'Technical detail', value: detail, copy: detail),
          if (t.isDirectory) ...[const SizedBox(height: Space.sm), TransferFiles(task: t, queue: queue)],
        ],
      ),
    );
  }
}

class _Fact extends StatelessWidget {
  const _Fact({required this.label, required this.value, this.copy});
  final String label;
  final String value;

  /// For things one copies, set in the mono face with a button.
  final String? copy;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final stacked = Layout.isPhone(context) || largeText(context);
    final name = Text(label).xSmall().muted();
    final text = Text(
      printable(value),
      style: TextStyle(
        fontSize: TypeScale.caption,
        color: cs.foreground,
        fontFamily: copy == null ? null : monoFont,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    final button = copy == null
        ? null
        : IconAction(
            icon: LucideIcons.copy,
            size: 12,
            tooltip: 'Copy ${label.toLowerCase()}',
            onPressed: () => unawaited(copyText(context, copy!, 'Copied')),
          );
    return Padding(
      padding: EdgeInsets.symmetric(vertical: copy == null ? 3 : 0),
      child: MergeSemantics(
        child: Row(
          crossAxisAlignment: button == null ? CrossAxisAlignment.start : CrossAxisAlignment.center,
          children: [
            if (!stacked) SizedBox(width: 120, child: name),
            Expanded(
              child: stacked
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [name, text],
                    )
                  : text,
            ),
            ?button,
          ],
        ),
      ),
    );
  }
}

/// The groups a folder's files are listed in, in this order.
enum _FileGroup {
  copying('Copying'),
  undecided('To decide'),
  failed('Failed'),
  waiting('Waiting'),
  skipped('Left out'),
  copied('Copied');

  const _FileGroup(this.label);
  final String label;

  static _FileGroup of(TransferFile f) => switch (f.status) {
    TransferFileStatus.active || TransferFileStatus.finishing => copying,
    TransferFileStatus.conflict => undecided,
    TransferFileStatus.failed => failed,
    TransferFileStatus.pending => waiting,
    TransferFileStatus.skipped => skipped,
    TransferFileStatus.done => copied,
  };
}

/// The files of a transferred folder, each with its own progress. Only the
/// rows in view are built, so many thousands do not matter.
class TransferFiles extends StatefulWidget {
  const TransferFiles({super.key, required this.task, required this.queue});
  final TransferTask task;
  final TransferQueue queue;

  @override
  State<TransferFiles> createState() => _TransferFilesState();
}

class _TransferFilesState extends State<TransferFiles> {
  final _scroll = ScrollController();
  _FileGroup? _only;
  var _groups = <_FileGroup, List<TransferFile>>{};
  DateTime? _sortedAt;
  TransferStatus? _sortedFor;
  var _loading = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    if (widget.task.filesLoaded) return;
    _loading = true;
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      await widget.queue.loadFiles(widget.task);
    } on Object catch (e) {
      _error = e;
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Sorted again at most once a second: a large folder reports progress
  /// more often than anyone can follow.
  void _sort() {
    final now = DateTime.now();
    final t = widget.task;
    if (_sortedAt != null &&
        _sortedFor == t.status &&
        t.files.length > 500 &&
        now.difference(_sortedAt!) < const Duration(seconds: 1)) {
      return;
    }
    _sortedAt = now;
    _sortedFor = t.status;
    _groups = {};
    for (final f in t.files) {
      if (f.isDirectory && f.status != TransferFileStatus.failed) continue;
      (_groups[_FileGroup.of(f)] ??= []).add(f);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.task;
    if (_loading) return const Text('Loading the list of files…').xSmall().muted();
    if (_error != null) return const Text('The list of files could not be read.').xSmall().muted();
    _sort();
    final only = _groups.containsKey(_only) ? _only : null;
    final shown = [
      for (final g in _FileGroup.values)
        if (only == null || g == only) ...?_groups[g],
    ];
    if (shown.isEmpty) {
      return Text(t.status == TransferStatus.completed ? 'All files were copied.' : 'No files have been listed yet.')
          .xSmall()
          .muted();
    }
    final cs = Theme.of(context).colorScheme;
    final rowHeight = math.max(28.0, MediaQuery.textScalerOf(context).scale(12) * 1.4 + 11);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: 2,
          runSpacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TransferFilter(
              label: 'All files',
              count: _groups.values.fold(0, (n, l) => n + l.length),
              selected: only == null,
              onSelect: () => setState(() => _only = null),
            ),
            for (final g in _FileGroup.values)
              if (_groups[g] case final list?)
                TransferFilter(
                  label: g.label,
                  count: list.length,
                  selected: only == g,
                  onSelect: () => setState(() => _only = g),
                ),
          ],
        ),
        const SizedBox(height: Space.xs),
        Container(
          height: math.min(shown.length * rowHeight, 260) + 2,
          decoration: BoxDecoration(
            color: cs.background,
            borderRadius: BorderRadius.circular(Theme.of(context).radiusSm),
            border: Border.all(color: cs.border),
          ),
          child: Scrollbar(
            controller: _scroll,
            child: ListView.builder(
              controller: _scroll,
              primary: false,
              itemExtent: rowHeight,
              itemCount: shown.length,
              itemBuilder: (context, i) => _FileRow(file: shown[i], running: t.status == TransferStatus.running),
            ),
          ),
        ),
      ],
    );
  }
}

class _FileRow extends StatelessWidget {
  const _FileRow({required this.file, required this.running});
  final TransferFile file;
  final bool running;

  @override
  Widget build(BuildContext context) {
    final f = file;
    final cs = Theme.of(context).colorScheme;
    final brightness = Theme.of(context).brightness;
    final group = _FileGroup.of(f);
    final narrow = Layout.isPhone(context) || largeText(context);
    final (icon, color) = switch (group) {
      _FileGroup.copying => (running ? LucideIcons.arrowRight : LucideIcons.pause, AppTheme.accentText(context)),
      _FileGroup.undecided => (LucideIcons.triangleAlert, StatusColors.text(StatusColors.warning, brightness)),
      _FileGroup.failed => (LucideIcons.circleAlert, AppTheme.destructiveText(context)),
      _FileGroup.waiting => (LucideIcons.clock, cs.mutedForeground),
      _FileGroup.skipped => (LucideIcons.circleSlash, cs.mutedForeground),
      _FileGroup.copied => (LucideIcons.check, StatusColors.text(StatusColors.success, brightness)),
    };
    final said = transferFileText(f, running: running);
    final size = f.transferred > 0 && f.transferred < f.size
        ? '${formatBytes(f.transferred)} of ${formatBytes(f.size)}'
        : formatBytes(f.size);
    final name = printable(f.path);
    return Semantics(
      container: true,
      label: '$name, $said${f.isDirectory ? '' : ', $size'}',
      excludeSemantics: true,
      child: Tooltip(
        tooltip: (_) => TooltipContainer(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Text(group == _FileGroup.waiting || group == _FileGroup.copied ? name : '$name\n$said'),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.sm),
          child: Row(
            children: [
              Icon(icon, size: 12, color: color),
              const SizedBox(width: Space.sm),
              Expanded(flex: 3, child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis).xSmall()),
              const SizedBox(width: Space.sm),
              if (group == _FileGroup.copying)
                Expanded(
                  flex: narrow ? 1 : 2,
                  child: TransferBar(
                    value: f.size == 0 ? 0 : (f.transferred / f.size).clamp(0, 1).toDouble(),
                    style: running ? TransferBarStyle.solid : TransferBarStyle.blocks,
                    height: 3,
                  ),
                )
              else if (group == _FileGroup.failed || group == _FileGroup.skipped || group == _FileGroup.undecided)
                Expanded(
                  flex: 2,
                  child: Text(
                    said,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: TypeScale.caption, color: color),
                  ),
                ),
              const SizedBox(width: Space.sm),
              if (!f.isDirectory && !(narrow && group != _FileGroup.waiting && group != _FileGroup.copied))
                Text(size, style: transferFigures).xSmall().muted(),
            ],
          ),
        ),
      ),
    );
  }
}

/// A choice of what a list shows, with how much there is of it.
class TransferFilter extends StatelessWidget {
  const TransferFilter({
    super.key,
    required this.label,
    required this.count,
    required this.selected,
    required this.onSelect,
  });
  final String label;
  final int count;
  final bool selected;
  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MergeSemantics(
      child: Semantics(
        selected: selected,
        label: '$label, ${formatCount(count)}',
        child: Toggle(
          value: selected,
          style: ButtonStyle.ghost(
            size: ButtonSize.small,
            density: Layout.isTouch(context) ? ButtonDensity.normal : ButtonDensity.dense,
          ),
          onChanged: (_) => onSelect(),
          child: ExcludeSemantics(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: label),
                  TextSpan(
                    text: '  ${formatCount(count)}',
                    style: TextStyle(color: cs.mutedForeground),
                  ),
                ],
              ),
              style: transferFigures.copyWith(
                fontSize: TypeScale.caption,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
