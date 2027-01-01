import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/providers.dart';
import '../../../app/theme/app_theme.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../../../shared/widgets/responsive.dart';
import '../transfer_overview.dart';
import '../transfer_queue.dart';
import 'transfer_details.dart';
import 'transfer_progress.dart';
import 'transfer_row.dart';

/// Every upload and download, running or not, from all servers.
class TransfersPage extends ConsumerStatefulWidget {
  const TransfersPage({super.key, this.section});

  /// The section to show; null for all.
  final String? section;

  static const path = '/transfers';
  static String at(TransferSection s) => '$path?section=${s.name}';

  @override
  ConsumerState<TransfersPage> createState() => _TransfersPageState();
}

class _TransfersPageState extends ConsumerState<TransfersPage> {
  late TransferSection? _section = TransferSection.parse(widget.section);
  final _search = TextEditingController();
  final _expanded = <String>{};

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() {}));
  }

  @override
  void didUpdateWidget(TransfersPage old) {
    super.didUpdateWidget(old);
    if (old.section != widget.section) _section = TransferSection.parse(widget.section);
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  bool _matches(TransferTask t) {
    final q = _search.text.trim().toLowerCase();
    return q.isEmpty ||
        t.name.toLowerCase().contains(q) ||
        t.server.label.toLowerCase().contains(q) ||
        t.remotePath.toLowerCase().contains(q) ||
        t.localPath.toLowerCase().contains(q);
  }

  /// Clears finished transfers, after a question when that deletes partial
  /// copies which could still be continued.
  Future<void> _clear(TransferQueue queue, bool Function(TransferTask) which, VoidCallback clear) async {
    final kept = queue.tasks.where((t) => t.isFinished && which(t) && t.partialBytes > 0 && !t.discardPending).length;
    if (kept > 0) {
      final ok = await confirmDialog(
        context,
        title: 'Delete partial copies too?',
        message:
            '${plural(kept, 'transfer')} left ${kept == 1 ? 'a partial copy' : 'partial copies'} behind. '
            'Taking ${kept == 1 ? 'it' : 'them'} off the list deletes ${kept == 1 ? 'it' : 'them'}, and '
            'Retry can no longer continue from there. Files that were copied completely stay.',
        confirmLabel: 'Clear and delete',
        destructive: true,
      );
      if (!ok) return;
    }
    clear();
  }

  @override
  Widget build(BuildContext context) {
    final queue = ref.watch(transferQueueProvider);
    final o = TransferOverview(queue.tasks);
    final phone = Layout.isPhone(context);
    if (queue.tasks.isEmpty) {
      return Column(
        children: [
          const PageHeader(title: 'Transfers', icon: LucideIcons.arrowUpDown),
          Expanded(
            child: queue.isLoading
                ? const Center(child: CircularProgressIndicator())
                : EmptyState(
                    icon: LucideIcons.arrowUpDown,
                    title: queue.loadFailed ? 'Earlier transfers could not be loaded' : 'No transfers',
                    message: queue.loadFailed
                        ? 'The log in Settings, Diagnostics says why. New transfers work as usual.'
                        : 'Uploads and downloads from the file browser are listed here. '
                              'They go on while you use other pages.',
                    action: PrimaryButton(
                      onPressed: () => context.go('/sftp'),
                      child: const Text('Open the file browser'),
                    ),
                  ),
          ),
        ],
      );
    }
    final canPause = o.running + o.waiting + o.recovering > 0;
    final canResume = queue.tasks.any(queue.canResume);
    final canRetry = queue.tasks.any((t) => t.status == TransferStatus.failed && queue.canRetry(t));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PageHeader(
          title: 'Transfers',
          icon: LucideIcons.arrowUpDown,
          subtitle: o.headline,
          actions: [
            if (canPause)
              OutlineButton(
                size: ButtonSize.small,
                leading: const Icon(LucideIcons.pause, size: 14),
                onPressed: () => unawaited(queue.pauseAll()),
                child: const Text('Pause all'),
              ),
            if (canResume)
              OutlineButton(
                size: ButtonSize.small,
                leading: const Icon(LucideIcons.play, size: 14),
                onPressed: queue.resumeAll,
                child: const Text('Resume all'),
              ),
            // A phone has no room for all of them.
            if (phone)
              MenuIconButton(
                items: () => [
                  if (canRetry)
                    MenuButton(
                      leading: const Icon(LucideIcons.rotateCw, size: 14),
                      onPressed: (_) => retryFailedTransfers(queue),
                      child: const Text('Retry failed'),
                    ),
                  if (o.results.isNotEmpty)
                    MenuButton(
                      leading: const Icon(LucideIcons.trash2, size: 14),
                      subMenu: _clearItems(queue, o),
                      child: const Text('Clear'),
                    ),
                  MenuButton(
                    leading: const Icon(LucideIcons.settings2, size: 14),
                    onPressed: (_) => context.go('/settings?section=sftp'),
                    child: const Text('Transfer settings'),
                  ),
                ],
              )
            else ...[
              if (canRetry)
                OutlineButton(
                  size: ButtonSize.small,
                  leading: const Icon(LucideIcons.rotateCw, size: 14),
                  onPressed: () => retryFailedTransfers(queue),
                  child: const Text('Retry failed'),
                ),
              if (o.results.isNotEmpty)
                Builder(
                  builder: (context) => OutlineButton(
                    size: ButtonSize.small,
                    trailing: const Icon(LucideIcons.chevronDown, size: 14),
                    onPressed: () => showDropdown<void>(
                      context: context,
                      builder: (_) => DropdownMenu(children: _clearItems(queue, o)),
                    ),
                    child: const Text('Clear'),
                  ),
                ),
              IconAction(
                icon: LucideIcons.settings2,
                tooltip: 'Transfer settings',
                onPressed: () => context.go('/settings?section=sftp'),
              ),
            ],
          ],
        ),
        if (o.unfinished > 0) _Summary(overview: o, onAttention: () => _showAttention(queue)),
        _filters(context, o, phone: phone),
        Expanded(child: _list(context, queue, o)),
      ],
    );
  }

  List<MenuItem> _clearItems(TransferQueue queue, TransferOverview o) => [
    if (o.count(TransferSection.completed) + o.count(TransferSection.cancelled) > 0)
      MenuButton(
        onPressed: (_) => unawaited(_clear(queue, (t) => t.status != TransferStatus.failed, queue.clearCompleted)),
        child: Text(o.count(TransferSection.cancelled) > 0 ? 'Completed and cancelled' : 'Completed'),
      ),
    if (o.failed > 0)
      MenuButton(
        onPressed: (_) => unawaited(_clear(queue, (t) => t.status == TransferStatus.failed, queue.clearFailed)),
        child: const Text('Failed'),
      ),
    if (o.failed > 0 && o.count(TransferSection.completed) + o.count(TransferSection.cancelled) > 0)
      MenuButton(
        onPressed: (_) => unawaited(_clear(queue, (_) => true, queue.clearFinished)),
        child: const Text('All finished'),
      ),
  ];

  /// Shows the first section with something that waits for the user.
  void _showAttention(TransferQueue queue) {
    final waiting = queue.tasks.where(TransferOverview.needsUser).map(TransferSection.of).toSet();
    _search.clear();
    setState(() => _section = TransferSection.values.where(waiting.contains).firstOrNull);
  }

  Widget _filters(BuildContext context, TransferOverview o, {required bool phone}) {
    final filters = [
      TransferFilter(
        label: 'All',
        count: TransferSection.values.fold(0, (n, s) => n + o.count(s)),
        selected: _section == null,
        onSelect: () => setState(() => _section = null),
      ),
      for (final s in TransferSection.values)
        if (s != TransferSection.cancelled || o.count(s) > 0 || _section == s)
          TransferFilter(
            label: s.label,
            count: o.count(s),
            selected: _section == s,
            onSelect: () => setState(() => _section = s),
          ),
    ];
    final search = TextField(
      controller: _search,
      placeholder: const Text('Find by name, path or server'),
      features: [
        const InputFeature.leading(Icon(LucideIcons.search, size: 14)),
        if (_search.text.isNotEmpty)
          InputFeature.trailing(IconAction(icon: LucideIcons.x, tooltip: 'Clear search', onPressed: _search.clear)),
      ],
    );
    if (phone) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs),
            child: Row(children: filters),
          ),
          Padding(padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.xs), child: search),
        ],
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.xl - Space.sm, Space.sm, Space.xl, Space.xs),
      child: Row(
        children: [
          Expanded(child: Wrap(spacing: 2, runSpacing: 2, children: filters)),
          const SizedBox(width: Space.md),
          SizedBox(width: 240, child: search),
        ],
      ),
    );
  }

  Widget _list(BuildContext context, TransferQueue queue, TransferOverview o) {
    final searching = _search.text.trim().isNotEmpty;
    final side = Layout.isPhone(context) ? Space.sm : Space.xl - Space.sm;
    final slivers = <Widget>[];
    for (final s in TransferSection.values) {
      if ((_section != null && _section != s) || o.count(s) == 0) continue;
      final all = queue.inSection(s);
      final tasks = searching ? all.where(_matches).toList() : all;
      if (tasks.isEmpty) continue;
      if (_section == null) {
        slivers.add(
          SliverToBoxAdapter(
            child: SectionLabel(
              s.label,
              padding: EdgeInsets.fromLTRB(side + Space.sm, Space.md, side + Space.sm, Space.xs),
            ),
          ),
        );
      }
      // Places in line make sense only with all of them in view.
      final sortable = s == TransferSection.queued && !searching && tasks.length > 1;
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(horizontal: side),
          sliver: sortable
              ? SliverReorderableList(
                  itemCount: tasks.length,
                  itemBuilder: (context, i) => KeyedSubtree(
                    key: ValueKey(tasks[i].id),
                    child: _row(queue, tasks[i], grip: _Grip(index: i)),
                  ),
                  onReorderItem: (from, to) => queue.move(tasks[from], to),
                  proxyDecorator: (child, _, _) => DecoratedBox(
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.card,
                      borderRadius: BorderRadius.circular(Theme.of(context).radiusMd),
                      border: Border.all(color: Theme.of(context).colorScheme.primary),
                    ),
                    child: child,
                  ),
                )
              : SliverList.builder(
                  itemCount: tasks.length,
                  itemBuilder: (context, i) => KeyedSubtree(key: ValueKey(tasks[i].id), child: _row(queue, tasks[i])),
                ),
        ),
      );
    }
    if (slivers.isEmpty) {
      return EmptyState(
        icon: searching ? LucideIcons.search : LucideIcons.arrowUpDown,
        title: searching
            ? 'Nothing found'
            : switch (_section) {
                TransferSection.active => 'Nothing is being transferred',
                TransferSection.queued => 'Nothing is waiting',
                final s => 'No ${s?.label.toLowerCase() ?? ''} transfers',
              },
        message: switch (_section) {
          _ when searching => 'No transfer here has that in its name, path or server.',
          TransferSection.queued => 'Transfers wait here when as many run already as the settings allow.',
          TransferSection.interrupted => 'Transfers that lose their connection are listed here until they go on.',
          _ => null,
        },
      );
    }
    return EverySecond(
      active: o.isTicking,
      builder: (context) => CustomScrollView(
        slivers: [
          ...slivers,
          const SliverToBoxAdapter(child: SizedBox(height: Space.lg)),
        ],
      ),
    );
  }

  Widget _row(TransferQueue queue, TransferTask t, {Widget? grip}) => TransferRow(
    task: t,
    queue: queue,
    grip: grip,
    expanded: _expanded.contains(t.id),
    onPressed: () => setState(() => _expanded.remove(t.id) || _expanded.add(t.id)),
  );
}

/// Tries every failed transfer again that can be.
void retryFailedTransfers(TransferQueue queue) {
  for (final t in queue.tasks.where((t) => t.status == TransferStatus.failed && queue.canRetry(t)).toList()) {
    queue.retry(t);
  }
}

/// Dragged with the mouse or a finger; the menu and Alt with the arrow keys
/// do the same.
class _Grip extends StatelessWidget {
  const _Grip({required this.index});
  final int index;

  @override
  Widget build(BuildContext context) {
    final touch = Layout.isTouch(context);
    return ExcludeSemantics(
      child: Tooltip(
        tooltip: (_) => const TooltipContainer(child: Text('Drag to change the order (Alt+Up, Alt+Down)')),
        child: ReorderableDragStartListener(
          index: index,
          child: MouseRegion(
            cursor: SystemMouseCursors.grab,
            child: SizedBox(
              width: touch ? 40 : 24,
              height: touch ? 40 : 32,
              child: Icon(LucideIcons.gripVertical, size: 14, color: Theme.of(context).colorScheme.mutedForeground),
            ),
          ),
        ),
      ),
    );
  }
}

/// All unfinished transfers together: how far, how fast, how long.
class _Summary extends StatelessWidget {
  const _Summary({required this.overview, required this.onAttention});
  final TransferOverview overview;
  final VoidCallback onAttention;

  @override
  Widget build(BuildContext context) {
    final phone = Layout.isPhone(context);
    return EverySecond(
      active: overview.isTicking,
      builder: (context) {
        final o = overview;
        final progress = o.progress;
        final figures = [
          if (progress != null) '${(progress * 100).floor()}%',
          if (o.running > 0) formatRate(o.rate),
          if (o.remaining case final left?) 'about ${formatDuration(left)} left',
        ];
        final numbers = Text(figures.join('   '), style: transferFigures).xSmall().muted();
        final attention = o.attentionText;
        return Padding(
          padding: EdgeInsets.fromLTRB(phone ? Space.lg : Space.xl, Space.md, phone ? Space.lg : Space.xl, 0),
          child: Wrap(
            spacing: Space.md,
            runSpacing: Space.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (progress != null)
                SizedBox(
                  width: phone ? double.infinity : 260,
                  child: Semantics(
                    label: 'All unfinished transfers',
                    child: TransferBar(
                      value: progress,
                      height: 6,
                      style: o.running > 0
                          ? TransferBarStyle.solid
                          : o.recovering > 0
                          ? TransferBarStyle.stripes
                          : TransferBarStyle.blocks,
                    ),
                  ),
                ),
              if (figures.isNotEmpty) numbers,
              if (attention != null)
                OutlineButton(
                  size: ButtonSize.small,
                  density: ButtonDensity.dense,
                  leading: Icon(
                    LucideIcons.triangleAlert,
                    size: 13,
                    color: StatusColors.text(StatusColors.warning, Theme.of(context).brightness),
                  ),
                  onPressed: onAttention,
                  child: Text(attention),
                ),
            ],
          ),
        );
      },
    );
  }
}
