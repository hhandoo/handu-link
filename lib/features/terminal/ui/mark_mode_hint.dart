import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/theme/app_theme.dart';
import '../../../shared/widgets/common.dart';

/// Shown over a terminal while text is selected with the keyboard: that the
/// keys do something else now, what they do, and how to leave.
class MarkModeHint extends StatelessWidget {
  const MarkModeHint({super.key, this.atBottom = false});

  /// Away from the end of the selection that moves, so it never hides it.
  final bool atBottom;

  static const _keys = [('↑↓←→', 'Extend'), ('Space', 'Start here'), ('Enter', 'Copy'), ('Esc', 'Leave')];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return IgnorePointer(
      child: Align(
        alignment: atBottom ? Alignment.bottomCenter : Alignment.topCenter,
        child: Semantics(
          container: true,
          liveRegion: true,
          label:
              'Selecting text. Arrow keys extend the selection, with Control by words. '
              'Space starts here, Enter copies, Escape leaves.',
          excludeSemantics: true,
          child: Container(
            key: const ValueKey('mark-mode-hint'),
            margin: const EdgeInsets.all(Space.sm),
            padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.xs + 2),
            decoration: BoxDecoration(
              color: theme.colorScheme.popover.withValues(alpha: 0.96),
              borderRadius: BorderRadius.circular(theme.radiusLg),
              border: Border.all(color: theme.colorScheme.primary),
            ),
            child: Wrap(
              spacing: Space.md,
              runSpacing: Space.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text('Selecting text').xSmall().medium(),
                for (final (key, does) in _keys)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      KeyHint(key),
                      const SizedBox(width: Space.xs),
                      Flexible(child: Text(does, maxLines: 1, overflow: TextOverflow.ellipsis).xSmall().muted()),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
