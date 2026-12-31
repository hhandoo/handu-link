import 'dart:async';

import 'package:flutter/foundation.dart' show ValueKey;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/core/platform/platform_info.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/terminal/ui/terminal_find_bar.dart';
import 'package:handu_link/features/terminal/ui/terminal_workspace.dart';
import 'package:handu_link/features/terminal/workspace_model.dart';
import 'package:handu_link/shared/shell/app_shortcuts.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' show EditableText, MenuButton, Text;

import '../support/app_harness.dart';
import '../support/fonts.dart';
import '../support/terminal_pane.dart';

const _enter = LogicalKeyboardKey.enter;
const _esc = LogicalKeyboardKey.escape;
const _right = LogicalKeyboardKey.arrowRight;
const _keyC = LogicalKeyboardKey.keyC;
const _keyV = LogicalKeyboardKey.keyV;
const _keyA = LogicalKeyboardKey.keyA;

/// The terminal pane as a person uses it: real key and mouse events go
/// through the app, and what the shell gets is read at its other end.
void main() {
  setUpAll(loadAppFonts);
  setUp(() => PlatformInfo.debugIsMacOS = false);
  tearDown(() => PlatformInfo.debugIsMacOS = null);

  void testApp(String name, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(name, body, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  group('focus', () {
    testApp('switching tabs moves the keyboard to the tab shown', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shellA) = await app.session('a');
      final (_, shellB) = await app.session('b');
      await app.key(_enter);
      expect((shellA.sent.toString(), shellB.sent.toString()), ('', '\r'));

      app.workspace.cycleTab();
      await app.pump();
      expect(app.workspace.focusedSession, same(a));
      await app.key(_enter);
      expect((shellA.sent.toString(), shellB.sent.toString()), ('\r', '\r'));
      await app.close();
    });

    testApp('it does in a narrow window too', (tester) async {
      final app = await TerminalApp.open(tester, size: const Size(620, 800));
      final (_, shellA) = await app.session('a');
      await app.session('b');
      app.workspace.cycleTab();
      await app.pump();
      await app.key(_enter);
      expect(shellA.sent.toString(), '\r');
      await app.close();
    });

    testWidgets('on Android it does while the on-screen keyboard is open, or by a real key', (tester) async {
      PlatformInfo.debugIsAndroid = true;
      addTearDown(() => PlatformInfo.debugIsAndroid = null);
      final app = await TerminalApp.open(tester, size: const Size(400, 800));
      final (a, _) = await app.session('a');
      final (b, _) = await app.session('b');
      app.workspace.cycleTab();
      await app.pump();
      expect((a.hasFocus, b.hasFocus), (false, false), reason: 'the keyboard is not opened');

      await tester.tapAt(app.at(a, 1, 1));
      await app.pump();
      expect(a.hasFocus, isTrue);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.resetViewInsets);
      await app.pump();
      app.workspace.cycleTab();
      await app.pump();
      expect((a.hasFocus, b.hasFocus), (false, true));

      tester.view.resetViewInsets();
      await app.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
      await app.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await app.pump();
      expect((a.hasFocus, b.hasFocus), (true, false));
      await app.close();
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testApp('it comes back after a closed tab, a menu, a dialog and a closed split', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, sa) = await app.session('a');
      final (b, _) = await app.session('b');
      app.workspace.closeSession(b.id);
      await app.pump();
      expect(a.hasFocus, isTrue, reason: 'closing tab');
      await app.click(app.at(a, 2, 2), buttons: kSecondaryMouseButton);
      expect(find.text('Select all'), findsWidgets);
      await app.key(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Select all'), findsNothing);
      expect(a.hasFocus, isTrue, reason: 'after menu');
      sa.sent.clear();
      final run = app.container.read(commandDispatcherProvider).run;
      run(AppCommand.sessionSettings);
      await app.pump();
      await app.tap('Done');
      await tester.pump(const Duration(seconds: 1));
      expect(a.hasFocus, isTrue, reason: 'after dialog');
      app.workspace.splitFocused(SplitAxis.horizontal);
      await app.pump();
      final c = app.workspace.focusedSession!;
      app.workspace.closeSession(c.id);
      await app.pump();
      expect(a.hasFocus, isTrue, reason: 'after closing split');
      await app.close();
    });

    testApp('clicking or dragging in the other half of a split makes it the one typed in', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session('a');
      app.workspace.splitFocused(SplitAxis.horizontal);
      final b = app.workspace.focusedSession!;
      await app.pump();
      final shells = app.connector.last.shells;
      shells.first.print('\x1b[H\x1b[2Jsome words');
      await app.pump();
      for (final s in shells) {
        s.sent.clear();
      }
      expect(app.workspace.focusedSession, same(b));

      await app.drag(app.at(a, 0, 0), app.at(a, 5, 0));
      expect(a.controller.selection, isNotNull);
      expect(app.workspace.focusedSession, same(a));
      await app.key(_enter);
      expect((shells.first.sent.toString(), shells.last.sent.toString()), ('\r', ''));
      await app.close();
    });
  });

  group('copy and paste', () {
    testApp('a mouse drag selects and Ctrl+C copies it', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shell) = await app.session('a', 'alpha beta gamma');
      await app.drag(app.at(a, 0, 0), app.at(a, 5, 0));
      await app.key(_keyC, ctrl: true);
      expect(app.clipboard, startsWith('alpha'));
      expect(shell.sent.toString(), isEmpty);
      expect(a.controller.selection, isNull);
      await app.key(_keyC, ctrl: true);
      expect(shell.sent.toString(), '\x03');
      await app.close();
    });

    testApp('held Ctrl+C copies once and never interrupts, held Ctrl+V pastes once', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shell) = await app.session('a', 'alpha beta');
      selectAllInTerminal(a);
      await app.key(_keyC, ctrl: true, repeats: 3);
      expect(app.clipboard, 'alpha beta');
      expect(shell.sent.toString(), isEmpty);

      await app.key(_keyV, ctrl: true, repeats: 3);
      expect(shell.sent.toString(), 'alpha beta');

      // An interrupt may repeat: that is what holding it asks for.
      shell.sent.clear();
      await app.key(_keyC, ctrl: true, repeats: 2);
      expect(shell.sent.toString(), '\x03\x03\x03');
      await app.close();
    });

    testApp('Ctrl+C on selected blanks interrupts and leaves the clipboard alone', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shell) = await app.session('a', 'x\r\n\r\n\r\n');
      app.clipboard = 'before';
      final buffer = a.terminal.buffer;
      a.controller.setSelection(buffer.createAnchor(0, 1), buffer.createAnchor(8, 1));
      await app.key(_keyC, ctrl: true);
      expect(shell.sent.toString(), '\x03');
      expect(app.clipboard, 'before');
      expect(a.controller.selection, isNull);
      await app.close();
    });

    testApp('select all takes whole lines up to the last output, also after a block selection', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session('a', 'a long first line\r\nshort');
      selectAllInTerminal(a);
      expect(await copyTerminalSelection(a), isTrue);
      expect(app.clipboard, 'a long first line\nshort');
      expect(a.controller.selection!.normalized.end.y, 1);
      await app.close();
    });
  });

  group('right-click', () {
    testApp('a quick right-click opens the menu, which copies the link under it', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session('a', 'see https://example.com/docs.');
      await app.click(app.at(a, 8, 0), buttons: kSecondaryMouseButton);
      expect(find.text('Select all'), findsOneWidget);
      expect(find.text('Open link'), findsOneWidget);
      // Nothing is known about any output here.
      final output = tester.widget<MenuButton>(
        find.ancestor(of: find.text('Copy last command output'), matching: find.byType(MenuButton)),
      );
      expect(output.enabled, isFalse);
      await app.tap('Copy link address');
      expect(app.clipboard, 'https://example.com/docs');
      expect(find.text('Select all'), findsNothing);
      await app.close();
    });

    testApp('it goes to a program that uses the mouse, and pastes when set to', (tester) async {
      final app = await TerminalApp.open(tester, settings: const AppSettings(rightClickPaste: true));
      final (a, shell) = await app.session('a');
      app.clipboard = 'pasted';
      await app.click(app.at(a, 3, 2), buttons: kSecondaryMouseButton);
      expect(shell.sent.toString(), 'pasted');
      expect(find.text('Select all'), findsNothing);

      shell.print('\x1b[?1000h\x1b[?1006h');
      await app.pump();
      shell.sent.clear();
      await app.click(app.at(a, 3, 2), buttons: kSecondaryMouseButton);
      expect(shell.sent.toString(), '\x1b[<2;4;3M\x1b[<2;4;3m');
      await app.close();
    });

    testApp('the last output is copied when the shell marks it', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session(
        'a',
        '\x1b]133;A\x07\$ \x1b]133;B\x07ls\r\n\x1b]133;C\x07one\r\ntwo\r\n\x1b]133;D;0\x07\x1b]133;A\x07\$ \x1b]133;B\x07',
      );
      await app.click(app.at(a, 3, 5), buttons: kSecondaryMouseButton);
      await app.tap('Copy last command output');
      expect(app.clipboard, 'one\ntwo');
      await app.close();
    });
  });

  group('find', () {
    String status(WidgetTester tester) => tester
        .widgetList<Text>(find.descendant(of: find.byType(TerminalFindBar), matching: find.byType(Text)))
        .map((t) => t.data)
        .whereType<String>()
        .firstWhere((t) => RegExp(r'^\d+ of|No results').hasMatch(t), orElse: () => '');

    Future<void> openFind(TerminalApp app) => app.key(LogicalKeyboardKey.keyF, ctrl: true, shift: true);

    testApp('its field has the keyboard, and Escape gives it back to the shell', (tester) async {
      final app = await TerminalApp.open(tester);
      final (_, shell) = await app.session('a', 'one two one');
      await openFind(app);
      final field = find.descendant(of: find.byType(TerminalFindBar), matching: find.byType(EditableText));
      expect(tester.widget<EditableText>(field).focusNode.hasPrimaryFocus, isTrue);
      tester.testTextInput.enterText('one');
      await app.pump();
      expect(status(tester), '2 of 2');
      expect(shell.sent.toString(), isEmpty);

      // Asked for again, it stays open with its text selected.
      await openFind(app);
      expect(
        tester.widget<EditableText>(field).controller.selection,
        const TextSelection(baseOffset: 0, extentOffset: 3),
      );

      await app.key(_esc);
      expect(find.byType(TerminalFindBar), findsNothing);
      await app.key(_enter);
      expect(shell.sent.toString(), '\r');
      await app.close();
    });

    testApp('it counts past a thousand matches and steps through them', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shell) = await app.session('a');
      shell.print([for (var i = 0; i < 4000; i++) 'match $i'].join('\r\n'));
      await app.pump();
      await openFind(app);
      tester.testTextInput.enterText('match');
      await app.pump();
      expect(status(tester), '4000 of 4000');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await app.pump();
      expect(status(tester), '3999 of 4000');
      // Round the end to the first, far outside what is highlighted.
      for (var i = 0; i < 2; i++) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await app.pump();
      }
      expect(status(tester), '1 of 4000');
      expect(a.terminal.buffer.lines.length, greaterThanOrEqualTo(4000));
      await app.close();
    });

    testApp('new output is counted, and the current match stays the one it was', (tester) async {
      final app = await TerminalApp.open(tester);
      final (_, shell) = await app.session('a', 'one\r\none\r\n');
      await openFind(app);
      tester.testTextInput.enterText('one');
      await app.pump();
      expect(status(tester), '2 of 2');
      shell.print('one\r\none\r\n');
      await app.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(status(tester), '2 of 4');
      await app.close();
    });
  });

  group('selecting with the keyboard', () {
    testApp('its hint fits in a very narrow pane', (tester) async {
      final app = await TerminalApp.open(tester, size: const Size(720, 500));
      final (a, _) = await app.session('a');
      for (var i = 0; i < 2; i++) {
        app.workspace.splitFocused(SplitAxis.horizontal);
        await app.pump();
      }
      app.workspace.focusedSession!.markMode.start();
      a.markMode.start();
      await app.pump();
      expectNoOverflow(tester);
      await app.close();
    });

    Future<void> mark(TerminalApp app) => app.key(LogicalKeyboardKey.keyM, ctrl: true, shift: true);

    testApp('arrows extend, Enter copies and leaves, nothing reaches the shell', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shell) = await app.session('a', 'alpha beta\r\ngamma delta\x1b[H');
      await mark(app);
      expect(find.byKey(const ValueKey('mark-mode-hint')), findsOneWidget);
      await app.key(_right, repeats: 1);
      await app.key(_right, ctrl: true);
      expect(await copyTerminalSelection(a), isTrue);
      expect(app.clipboard, 'alpha');
      await app.key(LogicalKeyboardKey.arrowDown);
      await app.key(LogicalKeyboardKey.end);
      await app.key(_keyA, character: 'a');
      await app.key(_enter);
      expect(app.clipboard, 'alpha beta\ngamma delta');
      expect(find.byKey(const ValueKey('mark-mode-hint')), findsNothing);
      expect(a.controller.selection, isNull);
      expect(shell.sent.toString(), isEmpty);
      // And the keys are the shell's again.
      await app.key(_enter);
      expect(shell.sent.toString(), '\r');
      await app.close();
    });

    testApp('Space starts over at the caret, Ctrl+C copies, Escape leaves', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shell) = await app.session('a', 'alpha beta\x1b[H');
      await mark(app);
      for (var i = 0; i < 6; i++) {
        await app.key(_right);
      }
      await app.key(LogicalKeyboardKey.space, character: ' ');
      await app.key(LogicalKeyboardKey.end);
      await app.key(_keyC, ctrl: true);
      expect(app.clipboard, 'beta');

      await mark(app);
      await app.key(_right);
      await app.key(_esc);
      expect(a.markMode.active, isFalse);
      expect(a.controller.selection, isNull);
      expect(shell.sent.toString(), isEmpty);
      await app.key(_esc);
      expect(shell.sent.toString(), '\x1b');
      await app.close();
    });

    testApp('a wide character is taken whole and the top scrolls into view', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shell) = await app.session('a', '漢字x\x1b[H');
      await mark(app);
      await app.key(_right);
      await app.key(_enter);
      expect(app.clipboard, '漢字');

      shell.print('\r\n${[for (var i = 0; i < 200; i++) 'line $i'].join('\r\n')}');
      await app.pump();
      await mark(app);
      double hint() => tester.getTopLeft(find.byKey(const ValueKey('mark-mode-hint'))).dy;
      final above = hint();
      expect(above, lessThan(app.at(a, 0, a.terminal.buffer.absoluteCursorY).dy));
      await app.key(LogicalKeyboardKey.home, ctrl: true);
      expect(hint(), greaterThan(above), reason: 'the hint makes room for the line being marked');
      expect(app.at(a, 0, 0).dy, greaterThan(0));
      await app.key(_enter);
      expect(app.clipboard, startsWith('漢字x\nline 0\n'));
      expect(app.clipboard, contains('line 19'));
      await app.close();
    });

    testApp('a click ends it', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session('a', 'alpha beta');
      await mark(app);
      await app.click(app.at(a, 2, 3));
      expect(a.markMode.active, isFalse);
      await app.close();
    });
  });

  group('links', () {
    testApp('Ctrl+click opens a shown address, a plain click does not', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session('a', 'see https://example.com/docs, or ftp://example.com/x');
      await app.click(app.at(a, 8, 0));
      expect(app.opened, isEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await app.click(app.at(a, 8, 0));
      await app.click(app.at(a, 40, 0));
      await app.click(app.at(a, 1, 0));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(app.opened, ['https://example.com/docs']);
      await app.close();
    });

    testApp('a link behind other text shows its real address before it opens', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session(
        'a',
        '\x1b]8;;https://evil.example/login\x07https://bank.example\x1b]8;;\x07\r\n'
            '\x1b]8;;file:///etc/passwd\x07readme\x1b]8;;\x07',
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await app.click(app.at(a, 3, 0));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(app.opened, isEmpty);
      expect(find.textContaining('https://evil.example/login'), findsOneWidget);
      await app.tap('Open');
      expect(app.opened, ['https://evil.example/login']);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await app.click(app.at(a, 2, 1));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(app.opened, hasLength(1));
      expect(find.text('Open this link?'), findsNothing);
      await app.close();
    });
  });

  testApp('only web addresses are offered as links, also when they are selected', (tester) async {
    final app = await TerminalApp.open(tester);
    final (a, _) = await app.session('a', 'ftp://example.com/x\r\nhttps://example.com/x\r\nhttps:///x');
    final buffer = a.terminal.buffer;
    for (final (y, length, link) in [(0, 19, null), (1, 21, 'https://example.com/x'), (2, 9, null)]) {
      a.controller.setSelection(buffer.createAnchor(0, y), buffer.createAnchor(length, y));
      expect(selectedLink(a), link);
    }
    await app.close();
  });

  group('shortcuts', () {
    testApp('Ctrl+digit shows that tab, or is typed when there is none', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session('a');
      final (b, shell) = await app.session('b');
      await app.key(LogicalKeyboardKey.digit1, ctrl: true);
      expect(app.workspace.focusedSession, same(a));
      await app.key(LogicalKeyboardKey.digit2, ctrl: true);
      expect(app.workspace.focusedSession, same(b));
      await app.key(LogicalKeyboardKey.digit7, ctrl: true);
      expect(app.workspace.focusedSession, same(b));
      expect(app.workspace.state.tabs, hasLength(2));
      expect(shell.closed, isFalse);
      await app.close();
    });

    testApp('holding Ctrl+digit types nothing in the tab it shows', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, shell) = await app.session('a');
      await app.session('b');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.digit1);
      await app.pump();
      expect(app.workspace.focusedSession, same(a));
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.digit1);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.digit1);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.digit1);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await app.pump();
      expect(shell.sent.toString(), isEmpty);
      await app.close();
    });

    testApp('holding the close key closes one pane', (tester) async {
      final app = await TerminalApp.open(tester);
      for (final n in ['a', 'b', 'c']) {
        final (s, _) = await app.session(n);
        unawaited(s.disconnect());
      }
      await app.pump();
      await app.key(LogicalKeyboardKey.keyW, ctrl: true, shift: true, repeats: 4);
      expect(app.workspace.state.tabs, hasLength(2));
      await app.close();
    });

    testApp('from another page they do not close or clear a terminal out of sight', (tester) async {
      final app = await TerminalApp.open(tester);
      final (a, _) = await app.session('a', 'kept');
      GoRouter.of(rootNavigatorKey.currentContext!).go('/connections');
      await app.pump();
      await app.key(LogicalKeyboardKey.keyW, ctrl: true, shift: true);
      await app.key(LogicalKeyboardKey.keyK, ctrl: true, shift: true);
      expect(app.workspace.state.tabs, hasLength(1));
      expect(a.terminal.buffer.getText(), contains('kept'));
      expect(app.connector.last.isConnected, isTrue);
      await app.close();
    });
  });

  testApp('the terminal follows the window size', (tester) async {
    final app = await TerminalApp.open(tester);
    final (a, shell) = await app.session('a');
    final before = (a.terminal.viewWidth, a.terminal.viewHeight);
    tester.view.physicalSize = const Size(1000, 600);
    await app.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(a.terminal.viewWidth, lessThan(before.$1));
    expect(a.terminal.viewHeight, lessThan(before.$2));
    expect(shell.sizes.last, (a.terminal.viewWidth, a.terminal.viewHeight));
    expectNoOverflow(tester);
    await app.close();
  });
}
