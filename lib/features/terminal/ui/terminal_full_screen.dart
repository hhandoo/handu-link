import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:window_manager/window_manager.dart';

import '../../../app/theme/app_theme.dart';
import '../../../core/platform/app_window.dart';
import '../../../shared/layout.dart';
import '../../../shared/shell/app_shortcuts.dart';
import '../../../shared/widgets/common.dart';
import 'terminal_key_bar.dart';

/// The terminals and nothing else. How to leave is said on entering and
/// again whenever the pointer goes to the top edge; a touch screen keeps
/// the button in view. Escape is not used for it: it belongs to the shell.
class TerminalFullScreen extends ConsumerStatefulWidget {
  const TerminalFullScreen({super.key, required this.onLeave, required this.keyBar, required this.child});
  final VoidCallback onLeave;

  /// Shows the keys an on-screen keyboard lacks under the terminal.
  final bool keyBar;
  final Widget child;

  @override
  ConsumerState<TerminalFullScreen> createState() => _TerminalFullScreenState();
}

class _TerminalFullScreenState extends ConsumerState<TerminalFullScreen> with WindowListener {
  static const _edge = 40.0;
  static const _shownFor = Duration(seconds: 5);

  bool _shown = true;
  Timer? _hide;

  @override
  void initState() {
    super.initState();
    if (AppWindow.hasDesktopWindow) windowManager.addListener(this);
    _hideLater();
  }

  @override
  void dispose() {
    _hide?.cancel();
    if (AppWindow.hasDesktopWindow) windowManager.removeListener(this);
    super.dispose();
  }

  /// The system took the window out of full screen (a gesture, its own key):
  /// the bars come back with it.
  @override
  void onWindowLeaveFullScreen() => widget.onLeave();

  void _hideLater() {
    _hide?.cancel();
    _hide = Timer(_shownFor, () {
      if (mounted) setState(() => _shown = false);
    });
  }

  void _onHover(PointerEvent e) {
    if (e.localPosition.dy > _edge) return;
    if (!_shown) setState(() => _shown = true);
    _hideLater();
  }

  @override
  Widget build(BuildContext context) {
    final touch = Layout.isTouch(context);
    return MouseRegion(
      opaque: false,
      onHover: _onHover,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Column(
            children: [
              Expanded(child: widget.child),
              if (widget.keyBar) const TerminalKeyBar(),
            ],
          ),
          if (touch)
            Positioned(top: 0, right: 0, child: _panel(context, [_leaveIcon()]))
          else if (_shown)
            Align(
              alignment: Alignment.topCenter,
              child: _panel(context, [
                const SizedBox(width: Space.xs),
                Semantics(liveRegion: true, child: const Text('Full-screen terminal').xSmall()),
                const SizedBox(width: Space.sm),
                KeyHint(ref.watch(keymapProvider).labelFor(AppCommand.terminalFullScreen)),
                const SizedBox(width: Space.sm),
                OutlineButton(
                  size: ButtonSize.small,
                  leading: const Icon(LucideIcons.minimize, size: 13),
                  onPressed: widget.onLeave,
                  child: const Text('Leave full screen'),
                ),
              ]),
            ),
        ],
      ),
    );
  }

  Widget _leaveIcon() =>
      IconAction(icon: LucideIcons.minimize, tooltip: 'Leave full screen', onPressed: widget.onLeave);

  Widget _panel(BuildContext context, List<Widget> children) {
    final theme = Theme.of(context);
    return Container(
      key: const ValueKey('leave-full-screen'),
      margin: const EdgeInsets.all(Space.sm),
      padding: const EdgeInsets.all(Space.xs),
      decoration: BoxDecoration(
        color: theme.colorScheme.popover.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(theme.radiusLg),
        border: Border.all(color: theme.colorScheme.border),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: children),
    );
  }
}
