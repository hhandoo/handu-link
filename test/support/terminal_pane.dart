import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';
import 'package:handu_link/features/terminal/terminal_session.dart';
import 'package:handu_link/features/terminal/ui/terminal_workspace.dart';
import 'package:handu_link/features/terminal/workspace_controller.dart';
import 'package:xterm2/xterm.dart' show CellOffset, TerminalView, TerminalViewState;

import 'app_harness.dart';
import 'fake_terminal.dart';
import 'test_env.dart';

/// The whole app with terminals on fake shells, and the keyboard, mouse,
/// clipboard and browser a test needs to use them as a person does.
class TerminalApp {
  TerminalApp._(this.tester, this.env, this.connector, this.container);

  final WidgetTester tester;
  final TestEnv env;
  final FakeConnector connector;
  final ProviderContainer container;
  String? clipboard;

  /// Addresses handed to the browser.
  final opened = <String>[];

  WorkspaceController get workspace => container.read(workspaceProvider.notifier);

  static Future<TerminalApp> open(
    WidgetTester tester, {
    AppSettings settings = const AppSettings(),
    Size size = const Size(1360, 860),
    List<Override> overrides = const [],
  }) async {
    final connector = FakeConnector();
    late final TerminalApp app;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      switch (call.method) {
        case 'Clipboard.setData':
          app.clipboard = (call.arguments as Map)['text'] as String?;
        case 'Clipboard.getData':
          return app.clipboard == null ? null : {'text': app.clipboard};
        case 'Clipboard.hasStrings':
          return {'value': app.clipboard != null};
      }
      return null;
    });
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    messenger.setMockMethodCallHandler(launcher, (call) async {
      if (call.method == 'launch') app.opened.add((call.arguments as Map)['url'] as String);
      return true;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      messenger.setMockMethodCallHandler(launcher, null);
    });
    final env = await pumpApp(
      tester,
      location: '/terminal',
      settings: settings,
      size: size,
      overrides: [sshConnectorProvider.overrideWithValue(connector), ...overrides],
    );
    final container = ProviderScope.containerOf(tester.element(find.byType(TerminalWorkspace, skipOffstage: false)));
    return app = TerminalApp._(tester, env, connector, container);
  }

  /// Pumps, and lets stream events that need the real event loop through.
  Future<void> pump() async {
    await settle(tester);
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  /// A connected session in a new tab, showing [text].
  Future<(TerminalSession, FakeShell)> session(String name, [String text = r'user@server:~$ ']) async {
    final s = workspace.openTarget(SshTarget(label: name, host: '$name.example.com', username: 'u'));
    await pump();
    return (s, await show(s, text));
  }

  /// Makes [text] all there is in [s], from its top left corner.
  Future<FakeShell> show(TerminalSession s, String text) async {
    final shell = connector.connections.expand((c) => c.shells).last;
    shell.print('\x1b[2J\x1b[3J\x1b[H$text');
    await pump();
    shell.sent.clear();
    return shell;
  }

  Finder pane(TerminalSession s) => find.byWidgetPredicate((w) => w is TerminalPane && w.session.id == s.id);

  /// Where the middle of [cell] is on the screen.
  Offset at(TerminalSession s, int x, int y) {
    final view = tester.state<TerminalViewState>(find.descendant(of: pane(s), matching: find.byType(TerminalView)));
    final r = view.renderTerminal;
    return r.localToGlobal(r.getOffset(CellOffset(x, y)) + Offset(r.cellSize.width / 2, r.cellSize.height / 2));
  }

  Future<TestGesture> press(Offset at, {int buttons = kPrimaryMouseButton}) =>
      tester.startGesture(at, kind: PointerDeviceKind.mouse, buttons: buttons);

  /// A click as short as a real quick one.
  Future<void> click(Offset at, {int buttons = kPrimaryMouseButton}) async {
    final g = await press(at, buttons: buttons);
    await tester.pump(const Duration(milliseconds: 40));
    await g.up();
    await pump();
  }

  Future<void> drag(Offset from, Offset to) async {
    final g = await press(from);
    await tester.pump(const Duration(milliseconds: 20));
    await g.moveTo(Offset.lerp(from, to, 0.5)!);
    await tester.pump(const Duration(milliseconds: 20));
    await g.moveTo(to);
    await tester.pump(const Duration(milliseconds: 20));
    await g.up();
    await pump();
  }

  Future<void> key(
    LogicalKeyboardKey key, {
    bool ctrl = false,
    bool shift = false,
    int repeats = 0,
    String? character,
  }) async {
    if (ctrl) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(key, character: character);
    for (var i = 0; i < repeats; i++) {
      await tester.sendKeyRepeatEvent(key, character: character);
    }
    await tester.sendKeyUpEvent(key);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    if (ctrl) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await pump();
  }

  /// A dialog or toast button by its text.
  Future<void> tap(String text) async {
    await tester.tap(find.text(text).last);
    await pump();
  }

  Future<void> close() => finish(tester, env);
}
