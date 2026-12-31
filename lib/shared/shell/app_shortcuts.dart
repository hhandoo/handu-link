import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/platform/platform_info.dart';

/// Every action reachable from the keyboard or the command palette.
enum AppCommand {
  commandPalette('Command palette'),
  quickConnect('Quick connect'),
  newConnection('New SSH connection'),
  duplicateTab('Duplicate tab'),
  closePane('Close pane'),
  splitRight('Split right'),
  splitDown('Split down'),
  nextTab('Next tab'),
  previousTab('Previous tab'),
  nextPane('Focus next pane'),
  previousPane('Focus previous pane'),
  find('Find in terminal'),
  zoomIn('Zoom in'),
  zoomOut('Zoom out'),
  zoomReset('Reset zoom'),
  clearTerminal('Clear terminal'),
  reconnect('Reconnect'),
  toggleFullscreen('Toggle full screen'),
  toggleSidebar('Toggle sidebar'),
  lockApp('Lock application'),
  openSettings('Open settings'),
  markMode('Select text with the keyboard'),
  copyLastOutput('Copy last command output'),
  terminalFullScreen('Full-screen terminal'),
  sessionSettings('Settings of this terminal'),
  showShortcuts('Keyboard shortcuts');

  const AppCommand(this.label);
  final String label;

  /// Commands that act on the focused terminal pane or the open tabs.
  static const terminalCommands = {
    duplicateTab,
    closePane,
    splitRight,
    splitDown,
    nextTab,
    previousTab,
    nextPane,
    previousPane,
    find,
    zoomIn,
    zoomOut,
    zoomReset,
    clearTerminal,
    reconnect,
    markMode,
    copyLastOutput,
    terminalFullScreen,
    sessionSettings,
  };

  /// Commands that end, clear or change the focused terminal without
  /// showing it. While another page is open they do nothing: the terminal
  /// they would act on is out of sight.
  static const onlyWhenShown = {closePane, clearTerminal, reconnect, zoomIn, zoomOut, zoomReset};

  /// Commands whose key may be held to run them again and again. For any
  /// other, holding the key a moment too long must not close a second pane
  /// or open a row of tabs.
  static const repeating = {zoomIn, zoomOut, nextTab, previousTab, nextPane, previousPane};

  /// Whether running this command now would do something, so the command
  /// palette can leave out the ones that would not. Keyboard shortcuts do
  /// not ask: a key that does nothing is expected, a listed command is not.
  bool isAvailable({
    required bool hasTerminal,
    required bool desktopWindow,
    required bool sidebarToggles,
    bool terminalShown = true,
  }) {
    if (!terminalShown && onlyWhenShown.contains(this)) return false;
    if (terminalCommands.contains(this)) return hasTerminal;
    return switch (this) {
      toggleFullscreen => desktopWindow,
      toggleSidebar => sidebarToggles,
      _ => true,
    };
  }
}

/// The key bindings. Terminal-safe on Linux/Windows: anything a shell or
/// TUI uses (Ctrl+letter, Alt+letter) is left alone and app shortcuts use
/// Ctrl+Shift. On macOS the Command key is free, so plain Cmd is used.
///
/// Ctrl+1 to Ctrl+9 go to a tab, and only while there is a tab of that
/// number. Alt+digit, which some terminals use, is a count for the next
/// command in bash and zsh and picks windows in irssi and weechat. The
/// control characters old terminals send for Ctrl+digit all have a key of
/// their own (Esc, Ctrl+\\, Ctrl+], Ctrl+^, Ctrl+_).
class AppKeymap {
  AppKeymap(this.paletteKey);

  /// Configurable palette letter (Settings → General).
  final LogicalKeyboardKey paletteKey;

  static LogicalKeyboardKey letter(String l) {
    final c = l.isEmpty ? 'K' : l.toUpperCase();
    return LogicalKeyboardKey(LogicalKeyboardKey.keyA.keyId + (c.codeUnitAt(0) - 65).clamp(0, 25));
  }

  SingleActivator _mod(LogicalKeyboardKey key, {bool shift = false}) => PlatformInfo.isMacOS
      ? SingleActivator(key, meta: true, shift: shift)
      : SingleActivator(key, control: true, shift: true);

  Map<AppCommand, List<SingleActivator>> get bindings => {
    AppCommand.commandPalette: [
      _mod(paletteKey),
      // Plain Ctrl+<key> as well, except while a terminal has focus.
      if (!PlatformInfo.isMacOS) SingleActivator(paletteKey, control: true),
    ],
    AppCommand.quickConnect: [_mod(LogicalKeyboardKey.keyO)],
    AppCommand.newConnection: [_mod(LogicalKeyboardKey.keyN)],
    AppCommand.duplicateTab: [_mod(LogicalKeyboardKey.keyT)],
    AppCommand.closePane: [_mod(LogicalKeyboardKey.keyW)],
    AppCommand.splitRight: [_mod(LogicalKeyboardKey.keyD)],
    AppCommand.splitDown: [
      PlatformInfo.isMacOS ? _mod(LogicalKeyboardKey.keyD, shift: true) : _mod(LogicalKeyboardKey.keyE),
    ],
    AppCommand.nextTab: [const SingleActivator(LogicalKeyboardKey.tab, control: true)],
    AppCommand.previousTab: [const SingleActivator(LogicalKeyboardKey.tab, control: true, shift: true)],
    AppCommand.nextPane: [_mod(LogicalKeyboardKey.bracketRight)],
    AppCommand.previousPane: [_mod(LogicalKeyboardKey.bracketLeft)],
    AppCommand.find: [_mod(LogicalKeyboardKey.keyF)],
    AppCommand.zoomIn: [
      _ctrlOrCmd(LogicalKeyboardKey.equal),
      _ctrlOrCmd(LogicalKeyboardKey.add),
      _ctrlOrCmd(LogicalKeyboardKey.numpadAdd),
    ],
    AppCommand.zoomOut: [_ctrlOrCmd(LogicalKeyboardKey.minus), _ctrlOrCmd(LogicalKeyboardKey.numpadSubtract)],
    AppCommand.zoomReset: [_ctrlOrCmd(LogicalKeyboardKey.digit0)],
    AppCommand.clearTerminal: [
      PlatformInfo.isMacOS ? _mod(LogicalKeyboardKey.keyK, shift: true) : _mod(LogicalKeyboardKey.keyL),
    ],
    AppCommand.reconnect: [_mod(LogicalKeyboardKey.keyR)],
    AppCommand.toggleFullscreen: [
      PlatformInfo.isMacOS
          ? const SingleActivator(LogicalKeyboardKey.keyF, meta: true, control: true)
          : const SingleActivator(LogicalKeyboardKey.f11),
    ],
    AppCommand.toggleSidebar: [_mod(LogicalKeyboardKey.keyB)],
    // Palette only: every short binding collides with a shell or DE key.
    AppCommand.lockApp: const [],
    AppCommand.openSettings: [
      PlatformInfo.isMacOS
          ? const SingleActivator(LogicalKeyboardKey.comma, meta: true)
          : const SingleActivator(LogicalKeyboardKey.comma, control: true),
    ],
    // Cmd+M minimizes a window on macOS.
    AppCommand.markMode: [_mod(LogicalKeyboardKey.keyM, shift: true)],
    AppCommand.copyLastOutput: [_mod(LogicalKeyboardKey.keyY, shift: true)],
    AppCommand.terminalFullScreen: [_mod(LogicalKeyboardKey.enter, shift: true)],
    AppCommand.sessionSettings: const [],
    // F1 on its own is for the programs in the terminal.
    AppCommand.showShortcuts: [PlatformInfo.isMacOS ? _mod(LogicalKeyboardKey.slash) : _mod(LogicalKeyboardKey.f1)],
  };

  static const _digits = [
    LogicalKeyboardKey.digit1,
    LogicalKeyboardKey.digit2,
    LogicalKeyboardKey.digit3,
    LogicalKeyboardKey.digit4,
    LogicalKeyboardKey.digit5,
    LogicalKeyboardKey.digit6,
    LogicalKeyboardKey.digit7,
    LogicalKeyboardKey.digit8,
    LogicalKeyboardKey.digit9,
  ];

  static String get tabKeysLabel => PlatformInfo.isMacOS ? '⌘1 to ⌘9' : 'Ctrl+1 to Ctrl+9';

  /// The tab [event] asks for, counted from 0, or null. A repeat counts as
  /// well: it shows the same tab again, where the key would otherwise be
  /// typed into the terminal the press just went to.
  static int? tabIndex(KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    for (final (i, digit) in _digits.indexed) {
      if (_ctrlOrCmd(digit).accepts(event, keyboard)) return i;
    }
    return null;
  }

  static SingleActivator _ctrlOrCmd(LogicalKeyboardKey key) =>
      PlatformInfo.isMacOS ? SingleActivator(key, meta: true) : SingleActivator(key, control: true);

  /// Human-readable label of the first binding ("⌘K", "Ctrl+Shift+K").
  String labelFor(AppCommand command) {
    final list = bindings[command];
    if (list == null || list.isEmpty) return '';
    final a = list.first;
    final parts = <String>[
      if (a.control) PlatformInfo.isMacOS ? '⌃' : 'Ctrl',
      if (a.meta) '⌘',
      if (a.alt) PlatformInfo.isMacOS ? '⌥' : 'Alt',
      if (a.shift) PlatformInfo.isMacOS ? '⇧' : 'Shift',
      _keyLabel(a.trigger),
    ];
    return PlatformInfo.isMacOS ? parts.join() : parts.join('+');
  }

  static String _keyLabel(LogicalKeyboardKey k) {
    if (k == LogicalKeyboardKey.tab) return 'Tab';
    if (k == LogicalKeyboardKey.equal) return '=';
    if (k == LogicalKeyboardKey.minus) return '-';
    if (k == LogicalKeyboardKey.bracketLeft) return '[';
    if (k == LogicalKeyboardKey.bracketRight) return ']';
    if (k == LogicalKeyboardKey.comma) return ',';
    if (k == LogicalKeyboardKey.slash) return '/';
    if (k == LogicalKeyboardKey.enter) return PlatformInfo.isMacOS ? '↩' : 'Enter';
    return k.keyLabel.toUpperCase();
  }

  /// Returns the command for [event], or null. [terminalFocused] disables
  /// bindings that would steal keys from the shell.
  AppCommand? match(KeyEvent event, {required bool terminalFocused}) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return null;
    final keyboard = HardwareKeyboard.instance;
    for (final entry in bindings.entries) {
      for (final a in entry.value) {
        if (terminalFocused &&
            !PlatformInfo.isMacOS &&
            a.control &&
            !a.shift &&
            entry.key == AppCommand.commandPalette) {
          continue;
        }
        if (a.accepts(event, keyboard)) return entry.key;
      }
    }
    return null;
  }
}

final keymapProvider = Provider<AppKeymap>(
  (ref) => AppKeymap(AppKeymap.letter(ref.watch(settingsProvider.select((s) => s.commandPaletteShortcut)))),
);

/// Executes commands; registered by the app shell.
class CommandDispatcher {
  void Function(AppCommand command)? handler;

  /// Shows the terminal tab at an index; false when there is none.
  bool Function(int index)? showTab;

  bool run(AppCommand command) {
    final h = handler;
    if (h == null) return false;
    h(command);
    return true;
  }
}

final commandDispatcherProvider = Provider<CommandDispatcher>((ref) => CommandDispatcher());

/// Key handler shared by the shell and every terminal view.
KeyEventResult handleGlobalKey(WidgetRef ref, KeyEvent event, {bool terminalFocused = false}) {
  final dispatcher = ref.read(commandDispatcherProvider);
  final command = ref.read(keymapProvider).match(event, terminalFocused: terminalFocused);
  if (command == null) {
    final tab = AppKeymap.tabIndex(event);
    return tab != null && (dispatcher.showTab?.call(tab) ?? false) ? KeyEventResult.handled : KeyEventResult.ignored;
  }
  if (event is KeyRepeatEvent && !AppCommand.repeating.contains(command)) return KeyEventResult.handled;
  return dispatcher.run(command) ? KeyEventResult.handled : KeyEventResult.ignored;
}
