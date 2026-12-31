import 'dart:async';

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:xterm2/xterm.dart' hide CursorStyle, TerminalThemes;

import '../../../app/providers.dart';
import '../../../app/theme/app_theme.dart';
import '../../../app/theme/terminal_themes.dart';
import '../../../core/platform/platform_info.dart';
import '../../../domain/entities/app_settings.dart';
import '../../../domain/entities/connection_profile.dart' show EnvironmentTag;
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/layout.dart';
import '../../../shared/shell/app_shell.dart' show sessionColor;
import '../../../shared/shell/app_shortcuts.dart';
import '../../../shared/widgets/common.dart';
import '../../../shared/widgets/hold_size.dart';
import '../../../shared/widgets/menu_at.dart';

import '../../ssh/ssh_target.dart';
import '../session_origin.dart';
import '../session_overrides.dart';
import '../autocomplete/completion_controller.dart';
import '../autocomplete/completion_engine.dart';
import '../autocomplete/completion_popup.dart';
import '../history/history_providers.dart';
import '../history/ui/history_search_dialog.dart';
import '../mark_mode.dart';
import '../terminal_clipboard.dart';
import '../terminal_links.dart';
import '../terminal_session.dart';
import '../workspace_controller.dart';
import '../workspace_model.dart';
import 'mark_mode_hint.dart';
import 'session_settings_dialog.dart';
import 'terminal_find_bar.dart';
import 'terminal_link_opening.dart';
import 'terminal_toolbar.dart';
import 'terminal_view_state.dart';

export 'terminal_view_state.dart';

class TerminalWorkspace extends ConsumerWidget {
  const TerminalWorkspace({super.key, this.active = true, this.holdSize = false});

  /// False while another page covers the terminals. The panes then stop
  /// animating and pause their listeners, but the pane tree itself keeps
  /// following the workspace, so a pane closed meanwhile is unmounted at
  /// once instead of outliving its session.
  final bool active;

  /// True while the space for the terminals is animating (the sidebar
  /// sliding): they keep their size until it settles, then take the new one.
  final bool holdSize;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(workspaceProvider);
    if (state.tabs.isEmpty) {
      return EmptyState(
        icon: LucideIcons.squareTerminal,
        title: 'No open terminals',
        message: 'Connect to a saved server or use quick connect to open a terminal.',
        action: Wrap(
          alignment: WrapAlignment.center,
          spacing: Space.sm,
          runSpacing: Space.sm,
          children: [
            PrimaryButton(
              leading: const Icon(LucideIcons.zap, size: 14),
              onPressed: () => ref.read(commandDispatcherProvider).run(AppCommand.quickConnect),
              child: Text(AppCommand.quickConnect.label),
            ),
            OutlineButton(
              leading: const Icon(LucideIcons.server, size: 14),
              onPressed: () => context.go('/connections'),
              child: const Text('Open SSH connections'),
            ),
          ],
        ),
      );
    }
    final fullScreen = ref.watch(terminalViewStateProvider.select((v) => v.fullScreen));
    final index = state.tabs.indexWhere((t) => t.id == state.activeTabId).clamp(0, state.tabs.length - 1);
    // Every tab stays mounted so terminal views keep their state. The ones
    // not on screen keep their size until they are shown: resizing a
    // terminal re-wraps all of its scrollback, and a hidden tab would
    // otherwise do that on every frame of a window resize.
    final stack = IndexedStack(
      index: index,
      sizing: StackFit.expand,
      children: [
        for (final (i, tab) in state.tabs.indexed)
          HoldSize(
            key: ValueKey(tab.id),
            hold: !active || holdSize || i != index,
            child: _PaneNodeView(
              tab: tab,
              node: tab.root,
              multiplePanes: tab.leaves.length > 1,
              onScreen: active && i == index,
            ),
          ),
      ],
    );
    // A phone has the key bar and the top bar's menu instead. The stack keeps
    // its place in the tree either way, so turning a window into a touch
    // layout (or back) does not rebuild every terminal.
    return TickerMode(
      enabled: active,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!Layout.isTouch(context) && !fullScreen) const TerminalToolbar(),
          Expanded(key: const ValueKey('terminal-stack'), child: stack),
        ],
      ),
    );
  }
}

class _PaneNodeView extends ConsumerWidget {
  const _PaneNodeView({required this.tab, required this.node, required this.multiplePanes, required this.onScreen});
  final WorkspaceTab tab;
  final PaneNode node;
  final bool multiplePanes;
  final bool onScreen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final n = node;
    switch (n) {
      case PaneLeaf():
        final session = ref.read(workspaceProvider.notifier).session(n.sessionId);
        if (session == null) return const SizedBox.shrink();
        return TerminalPane(
          // Global key: the pane keeps its state when the tree reshapes.
          key: GlobalObjectKey(session),
          session: session,
          focused: tab.focusedSessionId == n.sessionId,
          onScreen: onScreen,
          showHeader: multiplePanes,
        );
      case PaneSplit():
        return _SplitView(
          split: n,
          onRatio: (r) => ref.read(workspaceProvider.notifier).setRatio(tab.id, n.id, r),
          first: _PaneNodeView(tab: tab, node: n.first, multiplePanes: multiplePanes, onScreen: onScreen),
          second: _PaneNodeView(tab: tab, node: n.second, multiplePanes: multiplePanes, onScreen: onScreen),
        );
    }
  }
}

/// Two children with a draggable divider.
class _SplitView extends StatefulWidget {
  const _SplitView({required this.split, required this.onRatio, required this.first, required this.second});
  final PaneSplit split;
  final ValueChanged<double> onRatio;
  final Widget first;
  final Widget second;

  @override
  State<_SplitView> createState() => _SplitViewState();
}

class _SplitViewState extends State<_SplitView> {
  double? _dragRatio;
  bool _hover = false;
  static const _divider = 5.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final horizontal = widget.split.axis == SplitAxis.horizontal;
    return LayoutBuilder(
      builder: (context, constraints) {
        final total = (horizontal ? constraints.maxWidth : constraints.maxHeight) - _divider;
        final ratio = (_dragRatio ?? widget.split.ratio).clamp(0.1, 0.9);
        final a = total * ratio;
        final divider = MouseRegion(
          cursor: horizontal ? SystemMouseCursors.resizeColumn : SystemMouseCursors.resizeRow,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onDoubleTap: () => widget.onRatio(0.5),
            onPanUpdate: (d) => setState(() {
              final delta = horizontal ? d.delta.dx : d.delta.dy;
              _dragRatio = ((_dragRatio ?? widget.split.ratio) + delta / total).clamp(0.1, 0.9);
            }),
            onPanEnd: (_) {
              if (_dragRatio != null) widget.onRatio(_dragRatio!);
              _dragRatio = null;
            },
            child: SizedBox(
              width: horizontal ? _divider : null,
              height: horizontal ? null : _divider,
              child: Center(
                child: Container(
                  width: horizontal ? 1 : null,
                  height: horizontal ? null : 1,
                  color: _hover || _dragRatio != null ? theme.colorScheme.primary : theme.colorScheme.border,
                ),
              ),
            ),
          ),
        );
        final children = [
          SizedBox(width: horizontal ? a : null, height: horizontal ? null : a, child: widget.first),
          divider,
          Expanded(child: widget.second),
        ];
        return horizontal
            ? Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: children)
            : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
      },
    );
  }
}

/// Pastes the clipboard, asking first when it would send a line break.
///
/// Line endings, a lone carriage return included, become carriage returns,
/// as typed Enter keys; the breaks at the end are dropped when the setting
/// says so, so a pasted command waits for Enter. Any break left may run a
/// command. Bracketed paste is used when the remote program asked for it, so
/// editors and shells that support it never run pasted lines.
Future<void> pasteIntoTerminal(BuildContext context, WidgetRef ref, TerminalSession session) async {
  final data = await Clipboard.getData(Clipboard.kTextPlain);
  final raw = data?.text;
  if (raw == null || raw.isEmpty || !context.mounted) return;
  final settings = ref.read(settingsProvider);
  final text = TerminalClipboardText.forPaste(raw, trimTrailingNewline: settings.trimPasteTrailingNewline);
  if (text.isEmpty) return;
  if (settings.confirmMultilinePaste && TerminalClipboardText.hasLineBreak(text)) {
    final lines = TerminalClipboardText.lineCount(text);
    final shown = text.replaceAll('\r', '\n');
    final preview = shown.length > 600 ? '${shown.substring(0, 600)}…' : shown;
    final ok = await confirmDialog(
      context,
      title: lines == 1 ? 'Paste 1 line?' : 'Paste $lines lines?',
      message:
          '${lines == 1 ? 'The clipboard ends with a line break, so it' : 'The clipboard contains $lines lines. Each line'} '
          'may run as a command in the remote shell.\n\n'
          '$preview',
      confirmLabel: 'Paste',
    );
    if (!ok) return;
  }
  session.terminal.paste(text);
}

/// Copies the selection. Returns false when nothing is selected, or only
/// blanks; [clear] drops the selection either way.
Future<bool> copyTerminalSelection(TerminalSession session, {bool clear = false}) async {
  final text = TerminalClipboardText.selection(session.terminal, session.controller);
  if (clear) session.controller.clearSelection();
  if (text == null) return false;
  await Clipboard.setData(ClipboardData(text: text));
  return true;
}

void selectAllInTerminal(TerminalSession session) {
  final buffer = session.terminal.buffer;
  if (buffer.lines.length == 0) return;
  // The empty screen below the last output is not part of it.
  var last = buffer.lines.length - 1;
  while (last > buffer.absoluteCursorY && buffer.lines[last].getText().trim().isEmpty) {
    last--;
  }
  session.controller.setSelection(
    buffer.createAnchor(0, 0),
    buffer.createAnchor(session.terminal.viewWidth, last),
    // An earlier Alt+drag leaves the controller selecting blocks.
    mode: SelectionMode.line,
  );
}

/// Copies what the last command printed, when that is known for certain.
Future<void> copyLastOutput(BuildContext context, TerminalSession session) async {
  final text = session.capture.lastOutput;
  if (text == null) {
    showInfo(context, 'No finished command whose output is known');
    return;
  }
  await copyText(context, text, 'Output copied');
}

/// The xterm views on screen, by session id, for actions that need the view
/// rather than the session (scrolling).
final _terminalViews = <String, GlobalKey<TerminalViewState>>{};

void scrollTerminalToBottom(TerminalSession session) {
  final position = _terminalViews[session.id]?.currentState?.scrollableState?.position;
  if (position == null) return;
  position.jumpTo(position.maxScrollExtent);
}

/// The most cells a selected link may cover: a long signed address wraps
/// over a dozen lines or more, and no link comes near this.
const _linkCells = 8192;

/// The selected text when it is exactly one web address that may be opened.
String? selectedLink(TerminalSession session) {
  // The menu follows the selection as it is dragged. A larger selection than
  // any link is not read out of the scrollback at all.
  final range = session.controller.selection?.normalized;
  if (range == null || (range.end.y - range.begin.y + 1) * session.terminal.viewWidth > _linkCells) return null;
  final text = TerminalClipboardText.selection(session.terminal, session.controller)?.trim();
  return text == null || TerminalLinks.openable(text) == null ? null : text;
}

/// One terminal: optional header, find bar, the xterm view and state
/// overlays (connecting, failed, exited).
class TerminalPane extends ConsumerStatefulWidget {
  const TerminalPane({
    super.key,
    required this.session,
    required this.focused,
    required this.showHeader,
    this.onScreen = true,
  });
  final TerminalSession session;

  /// The pane in use in its tab.
  final bool focused;

  /// Its tab is the one shown, and no other page covers the terminals.
  final bool onScreen;
  final bool showHeader;

  @override
  ConsumerState<TerminalPane> createState() => _TerminalPaneState();
}

class _TerminalPaneState extends ConsumerState<TerminalPane> {
  final _focusNode = FocusNode(debugLabel: 'terminal');
  final _viewKey = GlobalKey<TerminalViewState>();

  /// Holds the focus of anything in the pane, its find field included.
  final _paneNode = FocusNode(debugLabel: 'terminal pane', canRequestFocus: false, skipTraversal: true);
  bool _bellFlash = false;
  bool _changeHintDismissed = false;
  Timer? _bellTimer;
  Timer? _copyOnSelectTimer;

  TerminalSession get s => widget.session;

  /// The session's suggestion list (autocomplete).
  late final CompletionController _completion = completionControllerFor(context, s);

  @override
  void initState() {
    super.initState();
    _terminalViews[s.id] = _viewKey;
    s.attachView();
    s.onBell = _onBell;
    _focusNode.addListener(() {
      s.hasFocus = _focusNode.hasFocus;
      if (_focusNode.hasFocus) ref.read(workspaceProvider.notifier).focus(s.id);
    });
    _overrides = s.overrides;
    s.addListener(_onSession);
    s.markMode
      ..addListener(_onMarkMode)
      ..onCopy = _onCopyMarked;
    if (widget.focused && widget.onScreen) _requestFocus();
  }

  SessionOverrides _overrides = SessionOverrides.none;

  void _onSession() {
    if (mounted && s.overrides != _overrides) setState(() => _overrides = s.overrides);
  }

  bool _marking = false;
  bool _markHintBelow = false;

  void _onMarkMode() {
    if (!mounted) return;
    final mode = s.markMode;
    if (mode.active != _marking) {
      setState(() => _marking = mode.active);
      // Started from a menu or the palette, which had the focus.
      if (_marking) _requestFocus();
    }
    final line = mode.line;
    if (line == null) return;
    revealTerminalLine(_viewKey.currentState, line, center: false);
    final scroll = _viewKey.currentState?.scrollableState?.position;
    if (scroll == null || !scroll.hasContentDimensions) return;
    final y = line * _viewKey.currentState!.renderTerminal.lineHeight - scroll.pixels;
    final below = y < scroll.viewportDimension / 2;
    if (below != _markHintBelow) setState(() => _markHintBelow = below);
  }

  @override
  void didUpdateWidget(TerminalPane old) {
    super.didUpdateWidget(old);
    final wanted = widget.focused && widget.onScreen;
    if (!wanted || (old.focused && old.onScreen)) return;
    // Focus opens Android's on-screen keyboard: only when it is open
    // already, or a real one is in use (its keys are down for a shortcut).
    // Asked of the view, as the shell takes the insets out of MediaQuery.
    if (PlatformInfo.isAndroid &&
        old.focused &&
        View.of(context).viewInsets.bottom == 0 &&
        HardwareKeyboard.instance.physicalKeysPressed.isEmpty) {
      return;
    }
    _requestFocus();
  }

  /// Gives the terminal the keyboard after this frame, unless the user is in
  /// a dialog or already elsewhere in this pane (the find field).
  void _requestFocus() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted || _paneNode.hasFocus || !(ModalRoute.of(context)?.isCurrent ?? true)) return;
    _focusNode.requestFocus();
  });

  @override
  void dispose() {
    _bellTimer?.cancel();
    _copyOnSelectTimer?.cancel();
    if (_terminalViews[s.id] == _viewKey) _terminalViews.remove(s.id);
    if (s.onBell == _onBell) s.onBell = null;
    if (_focusNode.hasFocus) s.hasFocus = false;
    try {
      s.controller.removeListener(_copyOnSelect);
    } on Object {
      // Controller already disposed with its session.
    }
    s.removeListener(_onSession);
    s.markMode.removeListener(_onMarkMode);
    if (s.markMode.onCopy == _onCopyMarked) s.markMode.onCopy = null;
    _focusNode.dispose();
    _paneNode.dispose();
    // The pane is keyed by its session, so it never shows another one.
    s.detachView();
    super.dispose();
  }

  void _onBell() {
    final mode = ref.read(settingsProvider).bellMode;
    if (mode == BellMode.none || !mounted) return;
    if (mode == BellMode.sound) unawaited(SystemSound.play(SystemSoundType.alert));
    setState(() => _bellFlash = true);
    _bellTimer?.cancel();
    _bellTimer = Timer(const Duration(milliseconds: 150), () {
      if (mounted) setState(() => _bellFlash = false);
    });
  }

  Future<void> _copy({bool clear = false}) => copyTerminalSelection(s, clear: clear);

  Future<void> _paste() async {
    await pasteIntoTerminal(context, ref, s);
    if (mounted) _focusNode.requestFocus();
  }

  void _selectAll() => selectAllInTerminal(s);

  Future<void> _acceptCompletion([Completion? chosen]) async {
    await acceptCompletion(context, _completion, chosen: chosen);
    if (mounted) _focusNode.requestFocus();
  }

  /// Keys held down whose press did something here.
  final _taken = <PhysicalKeyboardKey>{};

  /// What the key means, and what becomes of its repeats: when the press was
  /// taken here, holding the key must not send it to the shell. Ctrl+V would
  /// become ^V, and Ctrl+C an interrupt right after it copied.
  KeyEventResult _onKey(KeyEvent event) {
    final key = event.physicalKey;
    if (event is KeyUpEvent) return _taken.remove(key) ? KeyEventResult.handled : KeyEventResult.ignored;
    final result = _handleKey(event);
    if (event is KeyRepeatEvent) return _taken.contains(key) ? KeyEventResult.handled : result;
    result == KeyEventResult.handled ? _taken.add(key) : _taken.remove(key);
    return result;
  }

  /// Selecting text first, then the suggestion list, then clipboard keys,
  /// then the app's shortcuts, then the shell.
  KeyEventResult _handleKey(KeyEvent event) {
    if (s.markMode.active) return _markKey(event);
    final settings = ref.read(settingsProvider);
    final completion = handleCompletionKey(
      _completion,
      event,
      mode: settings.autocompleteMode,
      accept: _acceptCompletion,
    );
    if (completion != null) return completion;
    final action = TerminalClipboardKeys.match(
      event,
      hasSelection: s.controller.selection != null,
      apple: PlatformInfo.isMacOS,
      ctrlVPastes: settings.ctrlVPastes,
    );
    switch (action) {
      case TerminalClipboardAction.copy
          when !PlatformInfo.isMacOS &&
              !HardwareKeyboard.instance.isShiftPressed &&
              event.logicalKey == LogicalKeyboardKey.keyC &&
              TerminalClipboardText.selection(s.terminal, s.controller) == null:
        // Only blanks are selected: nothing to copy, so this is the interrupt.
        s.controller.clearSelection();
        return KeyEventResult.ignored;
      case TerminalClipboardAction.copy:
        // Ctrl+C clears what it copied, so the next one interrupts.
        unawaited(_copy(clear: !PlatformInfo.isMacOS));
        return KeyEventResult.handled;
      case TerminalClipboardAction.paste:
        unawaited(_paste());
        return KeyEventResult.handled;
      case TerminalClipboardAction.selectAll:
        _selectAll();
        return KeyEventResult.handled;
      case null:
        return handleGlobalKey(ref, event, terminalFocused: true);
    }
  }

  /// A key while text is selected with the keyboard. None reaches the shell.
  KeyEventResult _markKey(KeyEvent event) {
    final held = KeyModifiers.current();
    final mode = s.markMode;
    final move = TerminalMarkMode.moveFor(event, control: held.control, meta: held.meta, alt: held.alt);
    if (move != null) {
      mode.move(move);
      return KeyEventResult.handled;
    }
    if (event is KeyRepeatEvent) return KeyEventResult.handled;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter:
      case LogicalKeyboardKey.keyC when held.control || held.meta:
        unawaited(_copyMarked());
      case LogicalKeyboardKey.escape:
        mode.stop();
      case LogicalKeyboardKey.space:
        mode.startHere();
      default:
        // The app's own shortcuts still work.
        handleGlobalKey(ref, event, terminalFocused: true);
    }
    return KeyEventResult.handled;
  }

  void _onCopyMarked() => unawaited(_copyMarked());

  Future<void> _copyMarked() async {
    final copied = await copyTerminalSelection(s);
    s.markMode.stop();
    if (mounted) copied ? showSuccess(context, 'Copied') : showInfo(context, 'Nothing but blanks was selected');
  }

  Future<void> _copyCommand() async {
    final command = TerminalClipboardText.currentCommand(s.terminal, typed: s.capture.currentInput);
    if (command == null) {
      if (mounted) showInfo(context, 'No command on the cursor line');
      return;
    }
    await Clipboard.setData(ClipboardData(text: command));
    if (mounted) showSuccess(context, 'Command copied');
  }

  /// Whether the key is held that makes a click open a link: Cmd on macOS,
  /// Ctrl elsewhere, as TerminalView decides it for OSC 8 links.
  static bool get _linkKeyHeld =>
      PlatformInfo.isMacOS ? HardwareKeyboard.instance.isMetaPressed : HardwareKeyboard.instance.isControlPressed;

  /// The pointer is over an address and [_linkKeyHeld].
  bool _overLink = false;

  void _onHover(CellOffset cell) {
    final over = _linkKeyHeld && terminalLinkAt(s, cell) != null;
    if (over != _overLink) setState(() => _overLink = over);
  }

  void _onTapUp(CellOffset cell) {
    // A hyperlink the program set goes to onHyperlinkTap instead.
    if (!_linkKeyHeld || s.terminal.hyperlinkAt(cell) != null) return;
    final link = terminalLinkAt(s, cell);
    if (link != null) unawaited(openTerminalUrl(context, link.address));
  }

  void _openLink(({String address, bool hidden}) link) =>
      unawaited(link.hidden ? openTerminalHyperlink(context, link.address) : openTerminalUrl(context, link.address));

  /// [cell] is where the menu was opened, for the link under it.
  List<MenuItem> _menuItems([CellOffset? cell]) {
    final ws = ref.read(workspaceProvider.notifier);
    final settings = ref.read(settingsProvider);
    final apple = PlatformInfo.isMacOS;
    final keymap = ref.read(keymapProvider);
    final hasSelection = s.controller.selection != null;
    final selected = hasSelection ? selectedLink(s) : null;
    final link = selected != null
        ? (address: selected, hidden: false)
        : (cell == null ? null : terminalLinkAt(s, cell));
    final live = s.status == TerminalStatus.connected;
    Widget shortcut(String label) => Text(label).xSmall().muted();
    String clip(TerminalClipboardAction a) =>
        TerminalClipboardKeys.label(a, apple: apple, ctrlVPastes: settings.ctrlVPastes);
    return [
      if (hasSelection)
        MenuButton(
          leading: const Icon(LucideIcons.copy, size: 14),
          trailing: shortcut(clip(TerminalClipboardAction.copy)),
          onPressed: (_) => _copy(),
          child: const Text('Copy'),
        ),
      if (link != null)
        MenuButton(
          leading: const Icon(LucideIcons.externalLink, size: 14),
          onPressed: (_) => _openLink(link),
          child: const Text('Open link'),
        ),
      if (link != null)
        MenuButton(
          leading: const Icon(LucideIcons.link, size: 14),
          onPressed: (_) => unawaited(copyText(context, link.address, 'Link address copied')),
          child: const Text('Copy link address'),
        ),
      if (live)
        MenuButton(
          leading: const Icon(LucideIcons.clipboardPaste, size: 14),
          trailing: shortcut(clip(TerminalClipboardAction.paste)),
          onPressed: (_) => _paste(),
          child: const Text('Paste'),
        ),
      if (live)
        MenuButton(
          leading: const Icon(LucideIcons.terminal, size: 14),
          onPressed: (_) => _copyCommand(),
          child: const Text('Copy current command'),
        ),
      MenuButton(
        leading: const Icon(LucideIcons.clipboardList, size: 14),
        trailing: shortcut(keymap.labelFor(AppCommand.copyLastOutput)),
        // Only when it is known where the output starts and ends.
        enabled: s.capture.lastOutput != null,
        onPressed: (_) => unawaited(copyLastOutput(context, s)),
        child: Text(AppCommand.copyLastOutput.label),
      ),
      if (live && settings.autocompleteMode != AutocompleteMode.off)
        MenuButton(
          leading: const Icon(LucideIcons.sparkles, size: 14),
          trailing: shortcut(completionShortcutLabel()),
          onPressed: (_) => unawaited(_completion.open()),
          child: const Text('Suggest commands'),
        ),
      if (historyConnectionId(s) != null)
        MenuButton(
          leading: const Icon(LucideIcons.history, size: 14),
          onPressed: (_) => unawaited(showHistorySearch(context, ref, s)),
          child: const Text('Command history…'),
        ),
      MenuButton(
        leading: const Icon(LucideIcons.textSelect, size: 14),
        trailing: shortcut(clip(TerminalClipboardAction.selectAll)),
        onPressed: (_) => _selectAll(),
        child: const Text('Select all'),
      ),
      MenuButton(
        leading: const Icon(LucideIcons.textCursorInput, size: 14),
        trailing: shortcut(keymap.labelFor(AppCommand.markMode)),
        onPressed: (_) => s.markMode.start(),
        child: Text(AppCommand.markMode.label),
      ),
      const MenuDivider(),
      MenuButton(
        leading: const Icon(LucideIcons.search, size: 14),
        trailing: shortcut(keymap.labelFor(AppCommand.find)),
        onPressed: (_) => ref.read(terminalViewStateProvider.notifier).openFind(s.id),
        child: const Text('Find…'),
      ),
      MenuButton(
        leading: const Icon(LucideIcons.eraser, size: 14),
        trailing: shortcut(keymap.labelFor(AppCommand.clearTerminal)),
        onPressed: (_) => s.clear(),
        child: const Text('Clear'),
      ),
      const MenuDivider(),
      // A serial port takes one session at a time.
      if (s.canSplit) ...[
        MenuButton(
          leading: const Icon(LucideIcons.columns2, size: 14),
          onPressed: (_) {
            ws.focus(s.id);
            ws.splitFocused(SplitAxis.horizontal);
          },
          child: const Text('Split right'),
        ),
        MenuButton(
          leading: const Icon(LucideIcons.rows2, size: 14),
          onPressed: (_) {
            ws.focus(s.id);
            ws.splitFocused(SplitAxis.vertical);
          },
          child: const Text('Split down'),
        ),
      ],
      ...serialMenuItems(context, s),
      MenuButton(
        leading: const Icon(LucideIcons.refreshCw, size: 14),
        enabled: s.status != TerminalStatus.connecting,
        onPressed: (_) => s.reconnect(),
        child: Text(s.awaitingConnect ? 'Connect' : 'Reconnect'),
      ),
      if (live)
        MenuButton(
          leading: const Icon(LucideIcons.unplug, size: 14),
          onPressed: (_) => s.disconnect(),
          child: const Text('Disconnect'),
        ),
      const MenuDivider(),
      MenuButton(
        leading: const Icon(LucideIcons.settings2, size: 14),
        onPressed: (_) => unawaited(showSessionSettings(context, s)),
        child: Text(AppCommand.sessionSettings.label),
      ),
      MenuButton(
        leading: const Icon(LucideIcons.x, size: 14),
        onPressed: (_) => ws.closeSession(s.id),
        child: const Text('Close'),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    // Only the settings this build uses: any other setting saved must not
    // rebuild every terminal. The menu and the keys read theirs when used.
    final (copyOnSelect, rightClickPaste) = ref.watch(
      settingsProvider.select((s) => (s.copyOnSelect, s.rightClickPaste)),
    );
    final base = ref.watch(terminalProfileForProvider(s.origin.terminalProfileId));
    final profile = _overrides.applyTo(base);
    final lightThemeId = ref.watch(settingsProvider.select((s) => s.terminalLightThemeId));
    final zoom = ref.watch(terminalViewStateProvider.select((v) => v.zoom));
    final findOpen = ref.watch(terminalViewStateProvider.select((v) => v.findOpen.contains(s.id)));
    final theme = Theme.of(context);
    final spec = _overrides.themeId != null
        ? TerminalThemes.byId(profile.themeId)
        : TerminalThemes.forProfile(base, lightThemeId: lightThemeId, brightness: theme.brightness);

    if (copyOnSelect) {
      // Registered lazily; TerminalController notifies on selection change.
      s.controller.removeListener(_copyOnSelect);
      s.controller.addListener(_copyOnSelect);
    } else {
      s.controller.removeListener(_copyOnSelect);
    }

    final view = TerminalView(
      s.terminal,
      key: _viewKey,
      controller: s.controller,
      focusNode: _focusNode,
      autofocus: widget.focused && widget.onScreen,
      theme: spec.theme,
      textStyle: TerminalThemes.style(profile, zoom: zoom),
      cursorType: TerminalThemes.cursor(profile.cursorStyle),
      cursorBlink: profile.cursorBlink,
      padding: const EdgeInsets.all(6),
      keyboardAppearance: spec.dark ? Brightness.dark : Brightness.light,
      // On-screen keyboards report deletions as text edits. This type also
      // switches off suggestions, which would hold back typed letters.
      deleteDetection: PlatformInfo.isAndroid,
      keyboardType: PlatformInfo.isAndroid ? TextInputType.visiblePassword : TextInputType.emailAddress,
      // Runs before xterm's own shortcuts, so clipboard keys are decided here.
      onKeyEvent: (_, event) => _onKey(event),
      onPaste: _paste,
      mouseCursor: _overLink ? SystemMouseCursors.click : SystemMouseCursors.text,
      onHover: (_, cell) => _onHover(cell),
      onTapUp: (_, cell) => _onTapUp(cell),
      onHyperlinkTap: (target) => unawaited(openTerminalHyperlink(context, target)),
      // Called only for a click the program in the terminal did not take, so
      // the menu opens at once for a quick click too, and with Shift over a
      // program that uses the mouse.
      onSecondaryTapDown: (details, cell) {
        if (rightClickPaste) {
          unawaited(s.controller.selection != null ? _copy(clear: true) : _paste());
        } else if (!Layout.isTouch(context)) {
          // On a phone a long press selects text; the key bar has copy and
          // paste and the top bar has the rest of this menu.
          showMenuAt(context, details.globalPosition, _menuItems(cell));
        }
      },
    );

    final body = Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(
          color: spec.theme.background,
          // A press clears a selection or asks for the keyboard, never both,
          // and a drag does neither: without this the pane clicked in would
          // not be the one typed in.
          child: Listener(
            onPointerDown: (e) {
              if (e.kind == PointerDeviceKind.mouse && !_focusNode.hasFocus) _focusNode.requestFocus();
            },
            child: view,
          ),
        ),
        if (_bellFlash) IgnorePointer(child: ColoredBox(color: spec.theme.foreground.withValues(alpha: 0.08))),
        ListenableBuilder(listenable: s, builder: (context, _) => _overlay(context)),
        if (!Layout.isTouch(context))
          Positioned.fill(
            child: CompletionPopup(controller: _completion, viewKey: _viewKey, onAccept: _acceptCompletion),
          ),
        if (_marking) MarkModeHint(atBottom: _markHintBelow),
      ],
    );

    final environment = ref.watch(connectionEnvironmentProvider(_profileId));
    final production = environment == EnvironmentTag.production;
    final column = Container(
      // The focused pane of a split tab is outlined in the accent, inside
      // the production frame when there is one, so the two never merge.
      decoration: BoxDecoration(
        border: widget.showHeader
            ? Border.all(
                color: widget.focused ? theme.colorScheme.primary.withValues(alpha: 0.7) : const Color(0x00000000),
              )
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.showHeader) _header(context, environment),
          if (findOpen)
            TerminalFindBar(
              session: s,
              viewKey: _viewKey,
              onClose: () {
                ref.read(terminalViewStateProvider.notifier).closeFind(s.id);
                _focusNode.requestFocus();
              },
            ),
          if (s.origin case SshOrigin(:final target) when target.profileId != null && !_changeHintDismissed)
            ListenableBuilder(
              listenable: s,
              builder: (context, _) => s.status == TerminalStatus.connected
                  ? SettingsChangedHint(target: target, onDismiss: () => setState(() => _changeHintDismissed = true))
                  : const SizedBox.shrink(),
            ),
          Expanded(child: body),
        ],
      ),
    );
    // The environment rail runs down the pane's leading edge; production is
    // also framed in its colour, so typing into it is never a surprise. The
    // tree keeps its shape either way: the terminal view below has a global
    // key and is not moved when a connection's environment changes.
    return Focus(
      focusNode: _paneNode,
      child: Container(
        decoration: production ? BoxDecoration(border: Border.all(color: StatusColors.production)) : null,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (environment != EnvironmentTag.none) EnvironmentRail(environment: environment),
            Expanded(child: column),
          ],
        ),
      ),
    );
  }

  /// The saved connection this pane's shell came from, for its environment.
  String? get _profileId => switch (s.origin) {
    SshOrigin(:final target) => target.profileId,
    _ => null,
  };

  /// Copies once the selection stops changing: a drag over a large
  /// scrollback would otherwise read the buffer on every pointer move.
  void _copyOnSelect() {
    _copyOnSelectTimer?.cancel();
    // With the keyboard, Enter copies.
    if (s.controller.selection == null || s.markMode.active) return;
    _copyOnSelectTimer = Timer(const Duration(milliseconds: 200), () {
      if (mounted) unawaited(_copy());
    });
  }

  Widget _header(BuildContext context, EnvironmentTag environment) {
    final theme = Theme.of(context);
    final ws = ref.read(workspaceProvider.notifier);
    return GestureDetector(
      onTap: () => _focusNode.requestFocus(),
      child: Container(
        // A minimum, not a fixed height: large text sizes grow the header.
        constraints: const BoxConstraints(minHeight: 28),
        color: widget.focused ? theme.colorScheme.muted : theme.colorScheme.card,
        padding: const EdgeInsets.only(left: Space.sm),
        child: ListenableBuilder(
          listenable: s,
          builder: (context, _) => Row(
            children: [
              Expanded(
                child: TerminalSessionTitle(session: s, environment: environment, dotSize: 6),
              ),
              const SizedBox(width: Space.xs),
              IconAction(
                icon: LucideIcons.columns2,
                tooltip: s.splitBlockedReason ?? 'Split right',
                size: 12,
                onPressed: s.canSplit
                    ? () {
                        ws.focus(s.id);
                        ws.splitFocused(SplitAxis.horizontal);
                      }
                    : null,
              ),
              IconAction(
                icon: LucideIcons.rows2,
                tooltip: s.splitBlockedReason ?? 'Split down',
                size: 12,
                onPressed: s.canSplit
                    ? () {
                        ws.focus(s.id);
                        ws.splitFocused(SplitAxis.vertical);
                      }
                    : null,
              ),
              IconAction(icon: LucideIcons.x, tooltip: 'Close pane', size: 12, onPressed: () => ws.closeSession(s.id)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _overlay(BuildContext context) {
    final theme = Theme.of(context);
    final ws = ref.read(workspaceProvider.notifier);
    if (s.status == TerminalStatus.connected) return const SizedBox.shrink();
    if (s.status == TerminalStatus.connecting && s.terminal.buffer.lines.length > 1 && s.statusMessage == null) {
      return const SizedBox.shrink();
    }
    final failed = s.status == TerminalStatus.failed || s.status == TerminalStatus.disconnected;
    final connecting = s.status == TerminalStatus.connecting;
    return Align(
      alignment: connecting ? Alignment.center : Alignment.bottomCenter,
      child: Container(
        margin: const EdgeInsets.all(Space.lg),
        padding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: Space.md),
        constraints: const BoxConstraints(maxWidth: 560),
        decoration: BoxDecoration(
          color: theme.colorScheme.popover.withValues(alpha: 0.96),
          borderRadius: BorderRadius.circular(theme.radiusLg),
          border: Border.all(
            color: failed ? theme.colorScheme.destructive.withValues(alpha: 0.6) : theme.colorScheme.border,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (connecting)
              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(size: 16))
            else
              Icon(
                failed ? LucideIcons.circleAlert : LucideIcons.power,
                size: 16,
                color: failed ? AppTheme.destructiveText(context) : theme.colorScheme.mutedForeground,
              ),
            const SizedBox(width: Space.md),
            Flexible(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(switch (s.status) {
                    _ when s.awaitingConnect => 'Not connected',
                    TerminalStatus.connecting => 'Connecting to ${s.origin.address}…',
                    TerminalStatus.exited => 'Session ended',
                    TerminalStatus.disconnected => 'Connection lost',
                    _ => 'Connection failed',
                  }).small().medium(),
                  if (s.statusMessage != null) Text(s.statusMessage!).xSmall().muted(),
                  if (s.error?.hint != null) Text(s.error!.hint!).xSmall().muted(),
                ],
              ),
            ),
            if (!connecting) ...[
              const SizedBox(width: Space.md),
              PrimaryButton(
                size: ButtonSize.small,
                leading: const Icon(LucideIcons.refreshCw, size: 13),
                onPressed: () => s.reconnect(),
                child: Text(s.awaitingConnect ? 'Connect' : 'Reconnect'),
              ),
              const SizedBox(width: Space.xs),
              GhostButton(size: ButtonSize.small, onPressed: () => ws.closeSession(s.id), child: const Text('Close')),
            ],
          ],
        ),
      ),
    );
  }
}

/// The state of [s] in a word: shown beside its title, and read out with
/// its status dot.
String terminalStatusWord(TerminalSession s) => switch (s.status) {
  TerminalStatus.connected => 'Connected',
  TerminalStatus.connecting => 'Connecting',
  TerminalStatus.exited => s.statusMessage ?? 'Ended',
  TerminalStatus.disconnected => s.isReconnecting ? 'Reconnecting' : 'Disconnected',
  TerminalStatus.failed => 'Failed',
};

/// A terminal's title line, for a pane header and the toolbar: status dot,
/// the title the shell set ('root@vm: ~', in mono) or the connection's
/// name, the state in a word when it is not the usual "connected", and
/// "Production" for a production server.
class TerminalSessionTitle extends StatelessWidget {
  const TerminalSessionTitle({super.key, required this.session, required this.environment, this.dotSize = 7});
  final TerminalSession session;
  final EnvironmentTag environment;
  final double dotSize;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = session;
    final word = terminalStatusWord(s);
    final quiet = theme.colorScheme.mutedForeground;
    return Row(
      children: [
        StatusDot(color: sessionColor(s.status), size: dotSize, semanticLabel: word),
        const SizedBox(width: Space.sm),
        Flexible(
          child: Text(
            s.displayTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              // The shell's title is user@host and a path.
              fontFamily: s.remoteTitle != null ? monoFont : null,
            ),
          ),
        ),
        if (s.status != TerminalStatus.connected) ...[
          const SizedBox(width: Space.sm),
          ExcludeSemantics(
            child: Text(word, maxLines: 1, style: TextStyle(fontSize: 12, color: quiet)),
          ),
        ],
        if (environment == EnvironmentTag.production) ...[
          const SizedBox(width: Space.sm),
          Text(
            environment.label,
            maxLines: 1,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: StatusColors.text(StatusColors.production, theme.brightness),
            ),
          ),
        ],
      ],
    );
  }
}

/// "Reconnect to apply": the saved connection this session came from was
/// changed since it opened. The session keeps the settings it opened with;
/// the button opens the connection again in a new tab.
class SettingsChangedHint extends ConsumerWidget {
  const SettingsChangedHint({super.key, required this.target, required this.onDismiss});
  final SshTarget target;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(savedTargetChangedProvider(target)).value != true) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Container(
      key: const ValueKey('settings-changed-hint'),
      color: theme.colorScheme.muted,
      padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: Space.xs),
      child: Row(
        children: [
          Icon(LucideIcons.info, size: 13, color: theme.colorScheme.mutedForeground),
          const SizedBox(width: Space.sm),
          const Expanded(
            child: Text(
              'Reconnect to apply: this connection\'s saved settings changed. This tab keeps the ones it opened with.',
            ),
          ).xSmall(),
          GhostButton(
            size: ButtonSize.small,
            onPressed: () async {
              final profile = ref.read(effectiveConnectionProvider(target.profileId!));
              if (profile == null) return;
              await guarded(context, () => ref.read(workspaceProvider.notifier).openProfile(profile));
            },
            child: const Text('Open with new settings'),
          ),
          IconAction(icon: LucideIcons.x, tooltip: 'Dismiss', size: 13, onPressed: onDismiss),
        ],
      ),
    );
  }
}

/// Send break, DTR and RTS for a serial port that is open; nothing for
/// other sessions.
List<MenuItem> serialMenuItems(BuildContext context, TerminalSession s) {
  final c = s.serialControls;
  if (c == null) return const [];
  void run(void Function() action) {
    try {
      action();
    } on Object catch (e) {
      showError(context, e);
    }
    s.refresh();
  }

  return [
    MenuButton(
      leading: const Icon(LucideIcons.zap, size: 14),
      onPressed: (_) => unawaited(
        c.sendBreak().catchError((Object e) {
          if (context.mounted) showError(context, e);
        }),
      ),
      child: const Text('Send break'),
    ),
    MenuButton(
      leading: Icon(c.dtr ? LucideIcons.squareCheck : LucideIcons.square, size: 14),
      onPressed: (_) => run(() => c.setDtr(!c.dtr)),
      child: Text(c.dtr ? 'Lower DTR' : 'Raise DTR'),
    ),
    MenuButton(
      leading: Icon(c.rts ? LucideIcons.squareCheck : LucideIcons.square, size: 14),
      enabled: c.rtsControllable,
      onPressed: (_) => run(() => c.setRts(!c.rts)),
      child: Text(c.rts ? 'Lower RTS' : 'Raise RTS'),
    ),
    const MenuDivider(),
  ];
}
