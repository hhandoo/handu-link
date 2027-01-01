import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/utilities/format.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/widgets/common.dart';
import '../file_operations.dart';
import 'file_rows.dart';

/// The delete, move or change under way in a pane, how far it has got and a
/// way to stop it; afterwards what could not be done, until dismissed.
class FileOperationBar extends StatelessWidget {
  const FileOperationBar({super.key, required this.operation, required this.onStop, required this.onDismiss});
  final FileOperation operation;
  final VoidCallback onStop;
  final VoidCallback onDismiss;

  static String summary(FileOperation op) {
    final failed = op.failed;
    if (op.total == 1 && failed == 1) return op.failures.single.message;
    return '${op.kind.done} ${op.done} of ${plural(op.total, 'item')}; '
        '${failed == 1 ? '1 problem' : '$failed problems'}.';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final op = operation;
    final many = op.total > 1;
    // A bar that moves on its own only when motion is welcome.
    final still = MediaQuery.disableAnimationsOf(context);
    final name = printable(op.name);
    final inside = op.contents == 0 ? '' : ' (${plural(op.contents, 'item')} inside)';
    final text = !op.running
        ? summary(op)
        : op.stopping
        ? 'Stopping after $name…'
        : many
        ? '${op.kind.doing} ${op.done + 1} of ${op.total}: $name$inside'
        : '${op.kind.doing} $name…$inside';
    return Container(
      padding: const EdgeInsets.fromLTRB(Space.md, Space.xs, Space.xs, Space.xs),
      decoration: BoxDecoration(
        color: cs.card,
        border: Border(top: BorderSide(color: cs.border)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (op.running) ...[
            LinearProgressIndicator(value: many || still ? op.done / op.total : null, minHeight: 2),
            const SizedBox(height: Space.xs),
          ],
          Row(
            children: [
              if (!op.running) ...[
                Icon(LucideIcons.circleAlert, size: 14, color: AppTheme.destructiveText(context)),
                const SizedBox(width: Space.sm),
              ],
              Expanded(
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    text,
                    maxLines: op.running ? 1 : 3,
                    overflow: TextOverflow.ellipsis,
                    style: fileFigures,
                  ).xSmall(),
                ),
              ),
              if (op.running)
                IconAction(
                  icon: LucideIcons.x,
                  tooltip: op.kind == FileOperationKind.delete ? 'Stop deleting' : 'Stop',
                  size: 14,
                  onPressed: op.stopping ? null : onStop,
                )
              else ...[
                if (many || op.failed > 1)
                  GhostButton(
                    size: ButtonSize.small,
                    density: ButtonDensity.dense,
                    onPressed: () => showFileFailures(context, op),
                    child: const Text('Details'),
                  ),
                IconAction(icon: LucideIcons.x, tooltip: 'Dismiss', size: 14, onPressed: onDismiss),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// Every item that could not be done, and why.
Future<void> showFileFailures(BuildContext context, FileOperation op) => showAppDialog<void>(
  context,
  (ctx) => AppDialog(
    title: '${op.kind.done} ${op.done} of ${plural(op.total, 'item')}',
    subtitle: op.failed > op.failures.length
        ? 'The first ${op.failures.length} of ${op.failed} problems.'
        : plural(op.failed, 'problem'),
    icon: LucideIcons.circleAlert,
    iconColor: AppTheme.destructiveText(ctx),
    actions: [PrimaryButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Close'))],
    child: SizedBox(
      height: 280,
      child: ListView.builder(
        itemCount: op.failures.length,
        itemBuilder: (context, i) {
          final f = op.failures[i];
          return Padding(
            padding: const EdgeInsets.only(bottom: Space.sm),
            child: MergeSemantics(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(printable(f.path), style: const TextStyle(fontFamily: monoFont, fontSize: 12)),
                  Text(printable(f.message)).xSmall().muted(),
                ],
              ),
            ),
          );
        },
      ),
    ),
  ),
);
