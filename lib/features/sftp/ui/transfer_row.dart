import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../../../shared/widgets/menu_at.dart';
import '../../../shared/widgets/responsive.dart';
import '../transfer_overview.dart';
import '../transfer_queue.dart';
import 'transfer_actions.dart';
import 'transfer_details.dart';
import 'transfer_progress.dart';

/// The width of two actions and the menu.
const _threeButtons = 79.0;

/// One transfer: what it is, how far it is, what is going on, and what can
/// be done about it now.
class TransferRow extends StatelessWidget {
  const TransferRow({
    super.key,
    required this.task,
    required this.queue,
    required this.onPressed,
    this.expanded,
    this.grip,
  });
  final TransferTask task;
  final TransferQueue queue;
  final VoidCallback onPressed;

  /// Whether the details are open; null for a row that has none and goes to
  /// the transfers page.
  final bool? expanded;

  /// Drags a waiting transfer to another place.
  final Widget? grip;

  @override
  Widget build(BuildContext context) {
    final t = task;
    final cs = Theme.of(context).colorScheme;
    final actions = TransferActions(context, queue, t);
    final stacked = Layout.isPhone(context) || largeText(context);
    final look = transferLook(context, t);
    final status = t.statusText();
    final place = t.status == TransferStatus.queued && grip != null ? queue.waiting.indexOf(t) : -1;
    final figures = [
      if (t.status == TransferStatus.running && t.phase == TransferPhase.transferring) ...[
        if (t.bytesPerSecond > 0) formatRate(t.bytesPerSecond),
        ?t.remainingText,
      ],
      if (!t.isFinished && t.transferredBytes > 0) t.percentText,
      if (t.isFinished) formatRelative(t.finishedAt ?? t.updatedAt),
    ];

    final buttons = [
      if (actions.needed case final a?)
        OutlineButton(
          size: ButtonSize.small,
          density: stacked ? ButtonDensity.normal : ButtonDensity.dense,
          onPressed: a.run,
          child: Text(a.label),
        ),
      if (actions.primary case final a?) IconAction(icon: a.icon, tooltip: a.label, onPressed: a.run),
      if (actions.secondary case final a?) IconAction(icon: a.icon, tooltip: a.label, onPressed: a.run),
      MenuIconButton(size: 15, tooltip: 'More for ${t.shownName}', items: actions.menu),
    ];

    final title = Row(
      children: [
        Icon(t.isDirectory ? LucideIcons.folder : LucideIcons.file, size: 15, color: cs.mutedForeground),
        const SizedBox(width: Space.sm),
        Flexible(child: Text(t.shownName, maxLines: 1, overflow: TextOverflow.ellipsis).small().medium()),
        const SizedBox(width: Space.sm),
        Flexible(
          child: Text(
            '${t.isUpload ? 'Upload' : 'Download'} ${t.serverText}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ).xSmall().muted(),
        ),
        if (t.priority != TransferPriority.normal && !t.isFinished) ...[
          const SizedBox(width: Space.sm),
          Pill(label: '${t.priority.label} priority'),
        ],
      ],
    );
    final numbers = figures.isEmpty
        ? null
        : Text(
            figures.join('   '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: transferFigures,
          ).xSmall().muted();
    // The colour goes with trouble only; the icon tells the other states.
    final alarming = t.status == TransferStatus.failed || TransferOverview.needsUser(t);
    final line = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(look.icon, size: 13, color: look.color),
        ),
        const SizedBox(width: Space.sm - 2),
        Expanded(
          child: Text(
            status,
            maxLines: stacked ? 3 : 2,
            overflow: TextOverflow.ellipsis,
            style: transferFigures.copyWith(
              fontSize: TypeScale.caption,
              color: alarming ? look.color : cs.mutedForeground,
            ),
          ),
        ),
        if (!stacked && numbers != null) ...[const SizedBox(width: Space.md), numbers],
      ],
    );
    final hasBar = !t.isFinished || (t.status == TransferStatus.failed && t.transferredBytes > 0);
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        title,
        if (hasBar) ...[const SizedBox(height: Space.sm - 2), TransferBar.of(t)],
        const SizedBox(height: Space.sm - 2),
        line,
      ],
    );

    Widget press = PressableRow(
      label: [
        '${t.isDirectory ? 'Folder ' : ''}${t.shownName}',
        '${t.isUpload ? 'upload' : 'download'} ${t.serverText}',
        if (t.priority != TransferPriority.normal && !t.isFinished) '${t.priority.label.toLowerCase()} priority',
        status,
        if (place >= 0) 'number ${place + 1} in line',
        ...figures,
      ].join(', '),
      onPressed: onPressed,
      onSecondaryTapUp: (d) => showMenuAt(context, d.globalPosition, actions.menu()),
      builder: (context, state) => Container(
        padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.sm),
        decoration: BoxDecoration(
          color: state.highlight ? cs.muted.withValues(alpha: 0.5) : null,
          borderRadius: BorderRadius.circular(Theme.of(context).radiusMd),
        ),
        child: body,
      ),
    );
    if (expanded != null) {
      press = MergeSemantics(
        child: Semantics(expanded: expanded, child: press),
      );
    }
    if (place >= 0) {
      press = CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowUp, alt: true): () => queue.move(t, place - 1),
          const SingleActivator(LogicalKeyboardKey.arrowDown, alt: true): () => queue.move(t, place + 1),
        },
        child: press,
      );
    }

    final row = stacked
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              press,
              Padding(
                padding: const EdgeInsets.only(left: Space.sm),
                child: Row(
                  children: [
                    ?grip,
                    Expanded(child: numbers ?? const SizedBox.shrink()),
                    ...buttons,
                  ],
                ),
              ),
            ],
          )
        : Row(
            children: [
              ?grip,
              Expanded(child: press),
              const SizedBox(width: Space.xs),
              // Room for all three also where one is missing, so that the
              // figures of the rows stand below each other.
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: _threeButtons),
                child: Row(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.end, children: buttons),
              ),
            ],
          );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          row,
          if (expanded ?? false) TransferDetails(task: t, queue: queue),
        ],
      ),
    );
  }
}
