import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/providers.dart';
import '../../../app/theme/app_theme.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../transfer_overview.dart';
import '../transfer_queue.dart';
import 'transfer_progress.dart';
import 'transfer_row.dart';
import 'transfers_page.dart';

/// The transfers in one line at the foot of the file browser. Opens to what
/// is not done yet; the rest is on the transfers page.
class TransferPanel extends ConsumerStatefulWidget {
  const TransferPanel({super.key});

  @override
  ConsumerState<TransferPanel> createState() => _TransferPanelState();
}

class _TransferPanelState extends ConsumerState<TransferPanel> {
  bool _open = false;

  /// More are not listed here: one opens the page for them.
  static const _most = 50;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final queue = ref.watch(transferQueueProvider);
    if (queue.tasks.isEmpty) return const SizedBox.shrink();
    final o = TransferOverview(queue.tasks);
    final unsettled = [
      for (final s in TransferSection.values)
        if (s != TransferSection.completed && s != TransferSection.cancelled) ...queue.inSection(s),
    ];
    final phone = Layout.isPhone(context);
    final canRetry = unsettled.any((t) => t.status == TransferStatus.failed && queue.canRetry(t));
    return Container(
      decoration: BoxDecoration(
        color: cs.card,
        border: Border(top: BorderSide(color: cs.border)),
      ),
      child: EverySecond(
        active: o.isTicking,
        builder: (context) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _strip(context, o, phone: phone, list: unsettled.isNotEmpty),
            if (_open && unsettled.isNotEmpty) ...[
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(horizontal: Space.xs),
                  itemCount: unsettled.length.clamp(0, _most),
                  itemBuilder: (context, i) => TransferRow(
                    key: ValueKey(unsettled[i].id),
                    task: unsettled[i],
                    queue: queue,
                    onPressed: () => context.go(TransfersPage.at(TransferSection.of(unsettled[i]))),
                  ),
                ),
              ),
              if (canRetry || unsettled.length > _most)
                Padding(
                  padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.xs),
                  child: Row(
                    children: [
                      Expanded(
                        child: unsettled.length > _most
                            ? Text('${formatCount(unsettled.length - _most)} more').xSmall().muted()
                            : const SizedBox.shrink(),
                      ),
                      if (canRetry)
                        GhostButton(
                          size: ButtonSize.small,
                          density: ButtonDensity.dense,
                          onPressed: () => retryFailedTransfers(queue),
                          child: const Text('Retry failed'),
                        ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _strip(BuildContext context, TransferOverview o, {required bool phone, required bool list}) {
    final figures = [
      if (o.running > 0) formatRate(o.rate),
      if (o.remaining case final left? when !phone) '${formatDuration(left)} left',
    ];
    final attention = o.attentionText;
    final brightness = Theme.of(context).brightness;
    return Row(
      children: [
        Expanded(
          child: MergeSemantics(
            child: Semantics(
              expanded: list ? _open : null,
              child: PressableRow(
                label: ['Transfers', o.headline, ?attention, ...figures].join(', '),
                onPressed: list ? () => setState(() => _open = !_open) : () => context.go(TransfersPage.path),
                builder: (context, state) => Container(
                  constraints: BoxConstraints(minHeight: Layout.isTouch(context) ? Targets.minTouch : 32),
                  padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs),
                  child: Row(
                    children: [
                      Icon(
                        !list
                            ? LucideIcons.arrowUpDown
                            : _open
                            ? LucideIcons.chevronDown
                            : LucideIcons.chevronUp,
                        size: 14,
                        color: Theme.of(context).colorScheme.mutedForeground,
                      ),
                      const SizedBox(width: Space.sm),
                      if (!phone) ...[const Text('Transfers').xSmall().semiBold(), const SizedBox(width: Space.md)],
                      Flexible(
                        child: Text(
                          attention == null || !phone ? o.headline : attention,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: transferFigures.copyWith(
                            fontSize: TypeScale.caption,
                            color: attention != null && phone
                                ? StatusColors.text(StatusColors.warning, brightness)
                                : Theme.of(context).colorScheme.mutedForeground,
                          ),
                        ),
                      ),
                      if (o.progress case final progress? when o.running + o.recovering > 0) ...[
                        const SizedBox(width: Space.md),
                        SizedBox(
                          width: phone ? 56 : 120,
                          child: TransferBar(
                            value: progress,
                            style: o.running > 0 ? TransferBarStyle.solid : TransferBarStyle.stripes,
                          ),
                        ),
                      ],
                      if (figures.isNotEmpty) ...[
                        const SizedBox(width: Space.md),
                        Text(figures.join('   '), maxLines: 1, style: transferFigures).xSmall().muted(),
                      ],
                      if (o.unfinished > 0 && o.failed > 0 && !phone) ...[
                        const SizedBox(width: Space.md),
                        Text(
                          '${formatCount(o.failed)} failed',
                          style: transferFigures.copyWith(color: AppTheme.destructiveText(context)),
                        ).xSmall(),
                      ],
                      if (attention != null && !phone) ...[
                        const SizedBox(width: Space.md),
                        Text(
                          attention,
                          style: TextStyle(color: StatusColors.text(StatusColors.warning, brightness)),
                        ).xSmall(),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (list)
          IconAction(
            icon: LucideIcons.squareArrowOutUpRight,
            tooltip: 'Open transfers',
            size: 14,
            onPressed: () => context.go(TransfersPage.path),
          ),
        const SizedBox(width: Space.xs),
      ],
    );
  }
}

/// The transfers in the status bar, on every page: how many and how fast,
/// or that they need the user. Opens the transfers page.
class TransferIndicator extends ConsumerWidget {
  const TransferIndicator({super.key, this.iconOnly = false});

  /// For the bar of a phone, which has room for no words.
  final bool iconOnly;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ticking = ref.watch(transferQueueProvider.select((q) => q.activeCount > 0));
    return EverySecond(
      active: ticking,
      builder: (context) => Consumer(
        // What it shows, not the queue, which reports far more often.
        builder: (context, ref, _) {
          final (text, warn, count) = ref.watch(transferQueueProvider.select(_text));
          if (text.isEmpty) return const SizedBox.shrink();
          final brightness = Theme.of(context).brightness;
          final color = warn
              ? StatusColors.text(StatusColors.warning, brightness)
              : Theme.of(context).colorScheme.mutedForeground;
          void open() => context.go(TransfersPage.path);
          final icon = warn ? LucideIcons.triangleAlert : LucideIcons.arrowUpDown;
          if (iconOnly) {
            return IconAction(
              icon: icon,
              color: warn ? color : AppTheme.accentText(context),
              tooltip: 'Transfers: $text',
              onPressed: open,
            );
          }
          return PressableRow(
            label: 'Transfers: $text',
            onPressed: open,
            borderRadius: BorderRadius.circular(Theme.of(context).radiusSm),
            builder: (context, state) => Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 12, color: color),
                  const SizedBox(width: 4),
                  Text(
                    text,
                    maxLines: 1,
                    style: transferFigures.copyWith(
                      fontSize: TypeScale.caption,
                      color: color,
                      decoration: state.hovered ? TextDecoration.underline : null,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  static (String, bool, int) _text(TransferQueue q) {
    if (q.unfinishedCount == 0) return ('', false, 0);
    final o = TransferOverview(q.tasks);
    if (o.unfinished == 0) return ('', false, 0);
    final attention = o.attentionText;
    if (attention != null && o.running == 0) {
      return ('${plural(o.unfinished, 'transfer')}, $attention', true, o.unfinished);
    }
    if (o.running + o.waiting > 0) {
      final rate = o.running > 0 ? ', ${formatRate(o.rate)}' : '';
      return ('${plural(o.running + o.waiting, 'transfer')}$rate', false, o.unfinished);
    }
    return (o.headline, o.recovering > 0, o.unfinished);
  }
}
