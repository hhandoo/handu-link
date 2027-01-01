import 'dart:async';
import 'dart:ui' show Brightness, PointerDeviceKind;

import 'package:flutter/foundation.dart' show ValueKey;
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/app/theme/terminal_themes.dart';
import 'package:handu_link/core/platform/app_window.dart';
import 'package:handu_link/core/platform/platform_info.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/settings/app_lock.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';
import 'package:handu_link/features/terminal/connection_loss.dart';
import 'package:handu_link/features/terminal/terminal_session.dart';
import 'package:handu_link/features/terminal/ui/terminal_key_bar.dart';
import 'package:handu_link/features/terminal/ui/terminal_toolbar.dart';
import 'package:handu_link/shared/shell/app_shell.dart';
import 'package:handu_link/shared/shell/app_shortcuts.dart';
import 'package:handu_link/shared/shell/window_frame.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' show EditableText, LucideIcons, Switch;
import 'package:xterm2/xterm.dart' show TerminalCursorType, TerminalKey, TerminalView;

import '../support/app_harness.dart';
import '../support/fake_transfers.dart';
import '../support/fonts.dart';
import '../support/terminal_pane.dart';

const _enter = LogicalKeyboardKey.enter;

/// What the app around the terminals does for them.
void main() {
  setUpAll(loadAppFonts);
  setUp(() => PlatformInfo.debugIsMacOS = false);
  tearDown(() => PlatformInfo.debugIsMacOS = null);

  void testApp(String name, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(name, body, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  TerminalView view(TerminalApp app, TerminalSession s) =>
      app.tester.widget<TerminalView>(find.descendant(of: app.pane(s), matching: find.byType(TerminalView)));

  group('full-screen terminal', () {
    final leave = find.byKey(const ValueKey('leave-full-screen'));

    testApp('hides everything else, leaves Escape to the shell and says how to leave', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shell) = await app.session('a');
      final columns = a.terminal.viewWidth;
      await app.key(_enter, ctrl: true, shift: true);
      expect(find.byType(TopBar), findsNothing);
      expect(find.byType(TerminalToolbar), findsNothing);
      expect(a.terminal.viewWidth, greaterThan(columns));
      expect(tester.getSize(app.pane(a)), const Size(1360, 860));
      expect(leave, findsOneWidget);
      expect(find.text('Leave full screen'), findsOneWidget);
      expect(a.status, TerminalStatus.connected);

      shell.sent.clear();
      await app.key(LogicalKeyboardKey.escape);
      expect(shell.sent.toString(), '\x1b');
      expect(find.byType(TopBar), findsNothing);

      // The hint goes, and comes back at the top edge.
      await tester.pump(const Duration(seconds: 6));
      expect(leave, findsNothing);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(600, 400));
      await mouse.moveTo(const Offset(600, 5));
      await app.pump();
      await app.tap('Leave full screen');
      expect(find.byType(TopBar), findsOneWidget);
      expect(a.terminal.viewWidth, columns);
      await mouse.removePointer();
      await app.close();
    });

    testApp('its shortcut leaves too, and so does closing the last terminal', (tester) async {
      // With the app's own window buttons, which give way too.
      AppWindow.customFrame.value = true;
      addTearDown(() => AppWindow.customFrame.value = false);
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session('a');
      expect(find.byType(WindowButtons), findsOneWidget);
      await app.key(_enter, ctrl: true, shift: true);
      expect(find.byType(WindowButtons), findsNothing);
      await app.key(_enter, ctrl: true, shift: true);
      expect(find.byType(WindowButtons), findsOneWidget);
      expect(find.byType(TopBar), findsOneWidget);
      await app.key(_enter, ctrl: true, shift: true);
      app.workspace.closeSession(a.id);
      await app.pump();
      expect(find.byType(TopBar), findsOneWidget);
      await app.close();
    });

    testApp('leaving at once leaves the window as it was', (tester) async {
      // The machine's own window is asked for: on a Mac none is found while
      // the test says that it is not one.
      PlatformInfo.debugIsMacOS = null;
      var full = false;
      const channel = MethodChannel('window_manager');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'setFullScreen') full = (call.arguments as Map)['isFullScreen'] as bool;
        return call.method.startsWith('is') ? call.method == 'isFullScreen' && full : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final app = await TerminalApp.open(tester);
      await app.session('a');
      final run = app.container.read(commandDispatcherProvider).run;
      run(AppCommand.terminalFullScreen);
      await app.pump();
      expect(full, isTrue);
      run(AppCommand.terminalFullScreen);
      await app.pump();
      expect(full, isFalse);

      run(AppCommand.terminalFullScreen);
      run(AppCommand.terminalFullScreen);
      await app.pump();
      expect(find.byType(TopBar), findsOneWidget);
      expect(full, isFalse);
      await app.close();
    });

    testApp('locking the app leaves it, so the lock screen has its window buttons', (tester) async {
      AppWindow.customFrame.value = true;
      addTearDown(() => AppWindow.customFrame.value = false);
      final app = await TerminalApp.open(tester);
      // Deriving the key needs real time.
      await tester.runAsync(() => AppLockVault(app.env.secrets).setPassphrase('open sesame'));
      unawaited(app.container.read(settingsProvider.notifier).update((s) => s.copyWith(appLockEnabled: true)));
      await app.session('a');
      app.container.read(commandDispatcherProvider).run(AppCommand.terminalFullScreen);
      await app.pump();
      expect(find.byType(WindowButtons), findsNothing);
      app.container.read(appLockProvider.notifier).lock();
      await app.pump();
      expect(find.textContaining('is locked'), findsOneWidget);
      expect(find.byType(WindowButtons), findsOneWidget);
      await app.close();
    });

    testWidgets('on a phone the way out stays in view, and Back works', (tester) async {
      PlatformInfo.debugIsAndroid = true;
      addTearDown(() => PlatformInfo.debugIsAndroid = null);
      final app = await TerminalApp.open(tester, size: const Size(400, 800));
      await app.session('a');
      app.container.read(commandDispatcherProvider).run(AppCommand.terminalFullScreen);
      await app.pump();
      await tester.pump(const Duration(seconds: 6));
      expect(leave, findsOneWidget);
      expect(find.byType(TerminalKeyBar), findsOneWidget);
      expectNoOverflow(tester);
      await tester.binding.handlePopRoute();
      await app.pump();
      expect(leave, findsNothing);
      expect(app.workspace.sessions, hasLength(1));
      await app.close();
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });

  testWidgets('on a phone the key bar and on-screen keyboard select text too, and send nothing', (tester) async {
    PlatformInfo.debugIsAndroid = true;
    addTearDown(() => PlatformInfo.debugIsAndroid = null);
    final app = await TerminalApp.open(tester, size: const Size(400, 800));
    final (a, shell) = await app.session('a', 'alpha beta');
    final run = app.container.read(commandDispatcherProvider).run;
    run(AppCommand.markMode);
    await app.pump();
    expectNoOverflow(tester);
    await tester.tap(find.bySemanticsLabel('Left'));
    await tester.tap(find.bySemanticsLabel('Left'));
    await app.pump();
    a.terminal.textInput('x');
    expect(a.markMode.active, isTrue);
    a.terminal.keyInput(TerminalKey.enter);
    await app.pump();
    expect(shell.sent.toString(), isEmpty);
    expect(app.clipboard, 'ta');
    expect(a.markMode.active, isFalse);

    run(AppCommand.markMode);
    await app.pump();
    await tester.tap(find.text('Esc').last);
    await app.pump();
    expect(a.markMode.active, isFalse);
    expect(shell.sent.toString(), isEmpty);
    await tester.tap(find.text('Esc').last);
    await app.pump();
    expect(shell.sent.toString(), '\x1b');
    await app.close();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  group('a lost connection', () {
    testApp('in another tab is told with a way there, and marked until it is seen', (tester) async {
      final app = await TerminalApp.open(tester, settings: const AppSettings(autoReconnect: false));
      final (a, _) = await app.session('a');
      final lost = app.connector.last;
      await app.session('b');
      lost.drop();
      await app.pump();
      expect(find.text('Connection to a lost'), findsOneWidget);
      expect(find.byIcon(LucideIcons.unplug), findsWidgets);
      expect(app.container.read(connectionLossProvider), {a.id});
      // Until it has slid in.
      await settle(tester);
      await app.tap('Show');
      expect(app.workspace.focusedSession, same(a));
      expect(app.container.read(connectionLossProvider), isEmpty);
      await app.close();
    });

    testApp('on screen needs no message; behind another page it does', (tester) async {
      final app = await TerminalApp.open(tester, settings: const AppSettings(autoReconnect: false));
      final (a, _) = await app.session('a');
      app.connector.last.drop();
      await app.pump();
      expect(find.text('Connection to a lost'), findsNothing);

      unawaited(a.reconnect());
      await app.pump();
      expect(a.status, TerminalStatus.connected);
      GoRouter.of(rootNavigatorKey.currentContext!).go('/connections');
      await app.pump();
      app.connector.last.drop();
      await app.pump();
      expect(find.text('Connection to a lost'), findsOneWidget);
      // Until it has slid in.
      await settle(tester);
      await app.tap('Show');
      expect(tester.widget<AppShell>(find.byType(AppShell)).location, '/terminal');
      await app.close();
    });

    testApp('is told once for all terminals of a server', (tester) async {
      final app = await TerminalApp.open(tester, settings: const AppSettings(autoReconnect: false));
      final lost = <TerminalSession>[];
      for (var i = 0; i < 2; i++) {
        lost.add((await app.session('a')).$1);
      }
      final connections = app.connector.connections.toList();
      await app.session('b');
      for (final c in connections) {
        c.drop();
      }
      await app.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('Connection to a lost'), findsOneWidget);
      expect(app.container.read(connectionLossProvider), {for (final s in lost) s.id}, reason: 'each tab is marked');
      await app.close();
    });

    testApp('that transfers ran on is told by them, and names the terminals', (tester) async {
      final task = fakeTransfer('big.iso', TransferStatus.running, megabytes: 100, doneMegabytes: 67);
      final queue = FakeTransfers([task]);
      final app = await TerminalApp.open(
        tester,
        settings: const AppSettings(autoReconnect: false),
        overrides: [transferQueueProvider.overrideWith((ref) => queue)],
      );
      app.workspace.openTarget(const SshTarget(label: 'web-1', host: 'web-1.example.com', username: 'deploy'));
      await app.pump();
      final connection = app.connector.last;
      await app.session('b');
      connection.drop();
      await app.pump();
      task
        ..status = TransferStatus.interrupted
        ..phase = TransferPhase.waitingToReconnect;
      queue.emit(TransferEvent(TransferEventKind.connectionLost, task));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 3));
      expect(find.text('Connection to web-1 lost'), findsNothing);
      expect(find.text('The connection to web-1 was lost.'), findsOneWidget);
      expect(find.textContaining('A terminal on it was disconnected too.'), findsOneWidget);
      await app.close();
    });

    testApp('is told by the terminal when the transfers have nothing to say', (tester) async {
      final app = await TerminalApp.open(
        tester,
        settings: const AppSettings(autoReconnect: false),
        overrides: [
          transferQueueProvider.overrideWith((ref) => FakeTransfers([fakeTransfer('a', TransferStatus.running)])),
        ],
      );
      app.workspace.openTarget(const SshTarget(label: 'web-1', host: 'web-1.example.com', username: 'deploy'));
      await app.pump();
      final connection = app.connector.last;
      await app.session('b');
      connection.drop();
      await app.pump();
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Connection to web-1 lost'), findsOneWidget);
      await app.close();
    });

    testApp('closing a session or disconnecting it is not a loss', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session('a');
      final (b, _) = await app.session('b');
      await app.session('c');
      unawaited(a.disconnect());
      app.workspace.closeSession(b.id);
      await app.pump();
      expect(app.container.read(connectionLossProvider), isEmpty);
      expect(find.textContaining('lost'), findsNothing);
      await app.close();
    });
  });

  testApp('a tab is renamed, and an empty name gives it back its own', (tester) async {
    final app = await TerminalApp.open(tester);
    await app.session('a');
    Future<void> rename(String from, String to) async {
      await app.click(tester.getCenter(find.text(from).first), buttons: kSecondaryMouseButton);
      await app.tap('Rename tab');
      await tester.enterText(find.byType(EditableText).last, to);
      await app.tap('Rename');
      expect(tester.takeException(), isNull);
    }

    await rename('a', 'Database');
    expect(app.workspace.state.tabs.single.customTitle, 'Database');
    expect(find.text('Database'), findsWidgets);
    await rename('Database', ' ');
    expect(app.workspace.state.tabs.single.customTitle, isNull);
    expect(find.text('Database'), findsNothing);
    await app.close();
  });

  testApp('settings of one terminal change it alone and can be taken back', (tester) async {
    final app = await TerminalApp.open(tester);
    final (a, _) = await app.session('a');
    final (b, _) = await app.session('b');
    final before = app.container.read(settingsProvider);
    final size = view(app, b).textStyle.fontSize;
    app.container.read(commandDispatcherProvider).run(AppCommand.sessionSettings);
    await app.pump();
    expect(find.text('Settings of this terminal'), findsWidgets);
    await tester.tap(find.byIcon(LucideIcons.plus).last);
    await tester.tap(find.byType(Switch).last);
    await app.pump();
    expect(view(app, b).textStyle.fontSize, size + 1);
    expect(b.overrides.cursorBlink, !before.terminal.cursorBlink);
    expect(a.overrides.fontSize, isNull);
    expect(app.container.read(settingsProvider), same(before));

    await app.tap('Reset to profile');
    expect(view(app, b).textStyle.fontSize, size);
    await app.tap('Done');
    expectNoOverflow(tester);

    b.overrides = b.overrides.copyWith(themeId: 'nord', cursorStyle: CursorStyle.underline);
    await app.pump();
    expect(view(app, b).theme.background, TerminalThemes.byId('nord').theme.background);
    expect(view(app, b).cursorType, TerminalCursorType.underline);
    await app.close();
  });

  testApp('terminals follow light and dark mode when a scheme for light mode is set', (tester) async {
    final app = await TerminalApp.open(
      tester,
      settings: const AppSettings(themePreference: ThemePreference.light, terminalLightThemeId: 'solarized-light'),
    );
    final (a, _) = await app.session('a');
    expect(view(app, a).theme.background, TerminalThemes.byId('solarized-light').theme.background);
    unawaited(
      app.container.read(settingsProvider.notifier).update((s) => s.copyWith(themePreference: ThemePreference.dark)),
    );
    await app.pump();
    expect(view(app, a).theme.background, TerminalThemes.byId('handu-dark').theme.background);

    // A profile of its own keeps its scheme.
    final own = const TerminalProfile(id: 'p', name: 'Production', themeId: 'nord');
    expect(TerminalThemes.forProfile(own, lightThemeId: 'solarized-light', brightness: Brightness.light).id, 'nord');
    final json = const AppSettings(terminalLightThemeId: 'solarized-light').toJson();
    expect(AppSettings.fromJson(json).terminalLightThemeId, 'solarized-light');
    await app.close();
  });

  testApp('the shortcuts dialog lists every command and the terminal keys', (tester) async {
    final app = await TerminalApp.open(tester);
    await app.session('a');
    await app.key(LogicalKeyboardKey.f1, ctrl: true, shift: true);
    for (final text in ['Keyboard shortcuts', 'Ctrl+1 to Ctrl+9', 'Ctrl+C, Ctrl+Shift+C', 'Ctrl+Shift+M']) {
      expect(find.text(text), findsWidgets, reason: text);
    }
    expectNoOverflow(tester);
    await app.tap('Done');
    await app.close();
  });

  testApp('every shortcut is one command only', (tester) async {
    final keymap = AppKeymap(LogicalKeyboardKey.keyK);
    final seen = <String, AppCommand>{};
    for (final c in AppCommand.values) {
      final label = keymap.labelFor(c);
      if (label.isEmpty) continue;
      expect(seen[label], isNull, reason: '$label is both $c and ${seen[label]}');
      seen[label] = c;
    }
  });

  testApp('the command palette tells a screen reader its rows and the one selected', (tester) async {
    final handle = tester.ensureSemantics();
    final app = await TerminalApp.open(tester);
    await app.session('a');
    final said = <String>[];
    tester.binding.defaultBinaryMessenger.setMockDecodedMessageHandler<Object?>(SystemChannels.accessibility, (
      message,
    ) async {
      final data = (message! as Map)['data'];
      if (data is Map && data['message'] is String) said.add(data['message'] as String);
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockDecodedMessageHandler<Object?>(
        SystemChannels.accessibility,
        null,
      ),
    );
    await app.key(LogicalKeyboardKey.keyK, ctrl: true);
    if (find.textContaining('Full-screen terminal').evaluate().isEmpty) {
      app.container.read(commandDispatcherProvider).run(AppCommand.commandPalette);
      await app.pump();
    }
    tester.testTextInput.enterText('full-screen term');
    await app.pump();
    expect(said.last, startsWith('Full-screen terminal'));
    final row = tester.getSemantics(find.bySemanticsLabel(RegExp('^Full-screen terminal')));
    expect(row.flagsCollection.isButton, isTrue);
    expect(row.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    tester.semantics.tap(find.semantics.byLabel(RegExp('^Full-screen terminal')));
    await app.pump();
    expect(find.byType(TopBar), findsNothing);
    handle.dispose();
    await app.close();
  });
}
