import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../app/providers.dart';
import '../../core/platform/platform_info.dart';
import '../../features/terminal/terminal_clipboard.dart';
import '../dialogs/app_dialogs.dart';
import '../widgets/common.dart';
import 'app_shortcuts.dart';

/// Every keyboard shortcut with its key: in Settings and in the shortcuts
/// dialog.
class ShortcutList extends ConsumerWidget {
  const ShortcutList({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final keymap = ref.watch(keymapProvider);
    final ctrlVPastes = ref.watch(settingsProvider.select((s) => s.ctrlVPastes));
    final mac = PlatformInfo.isMacOS;
    String clip(TerminalClipboardAction a) => TerminalClipboardKeys.label(a, apple: mac, ctrlVPastes: ctrlVPastes);
    Widget row(String label, Widget keys) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: MergeSemantics(
        child: Row(
          children: [
            Expanded(child: Text(label).small()),
            keys,
          ],
        ),
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final c in AppCommand.values)
          row(
            c.label,
            keymap.labelFor(c).isEmpty
                ? const Text('In the command palette').xSmall().muted()
                : KeyHint(keymap.labelFor(c)),
          ),
        row('Go to tab 1 to 9', KeyHint(AppKeymap.tabKeysLabel)),
        const Divider(),
        for (final (label, keys) in [
          ('Copy (terminal)', mac ? clip(TerminalClipboardAction.copy) : 'Ctrl+C, Ctrl+Shift+C'),
          ('Paste (terminal)', mac || !ctrlVPastes ? clip(TerminalClipboardAction.paste) : 'Ctrl+V, Ctrl+Shift+V'),
          ('Select all (terminal)', clip(TerminalClipboardAction.selectAll)),
          ('Open the link under the pointer', mac ? '⌘ click' : 'Ctrl+click'),
          ('Scroll page', 'Shift+PgUp / PgDn'),
        ])
          row(label, KeyHint(keys)),
      ],
    );
  }
}

Future<void> showShortcutsDialog(BuildContext context) => showAppDialog<void>(
  context,
  (ctx) => AppDialog(
    title: 'Keyboard shortcuts',
    icon: LucideIcons.keyboard,
    width: 520,
    actions: [PrimaryButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Done'))],
    child: const ShortcutList(),
  ),
);
