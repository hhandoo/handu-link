import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/gestures.dart' show kDoubleTapTimeout, kSecondaryButton;
import 'package:flutter/rendering.dart' show RenderEditable;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/app/theme/app_theme.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/settings/app_lock.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/text_content.dart';
import 'package:handu_link/features/sftp/ui/file_pane.dart';
import 'package:handu_link/features/sftp/ui/text_editor_dialog.dart';
import 'package:handu_link/features/sftp/ui/text_editor_field.dart';
import 'package:handu_link/shared/dialogs/app_dialogs.dart';
import 'package:handu_link/shared/widgets/common.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../support/app_harness.dart' hide settle;
import '../support/fonts.dart';
import '../support/test_env.dart';

/// The editor over real files on this computer.
void main() {
  setUpAll(loadAppFonts);

  late Directory dir;
  setUp(() => dir = Directory(Directory.systemTemp.createTempSync('editor-').resolveSymbolicLinksSync()));
  tearDown(() => dir.deleteSync(recursive: true));
  String at(String name) => p.join(dir.path, name);
  String read(String name) => File(at(name)).readAsStringSync();

  /// Files and processes answer in real time: goes on while the editor reads or
  /// writes, unless it waits for an answer.
  Future<void> settle(WidgetTester tester) async {
    bool busy() =>
        (find.text('Opening…').evaluate().isNotEmpty || find.text('Saving…').evaluate().isNotEmpty) &&
        find.byType(AppDialog).evaluate().isEmpty;
    for (var i = 0, quiet = 0; quiet < 40 && i < 2000; i++) {
      quiet = busy() ? 0 : quiet + 1;
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> until(WidgetTester tester, bool Function() done, String what) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await settle(tester);
    }
    expect(done(), isTrue, reason: what);
  }

  final editor = find.byType(TextEditorField);
  final body = find.descendant(of: editor, matching: find.byType(TextField));
  final modified = find.text('Modified');
  TextEditorController text(WidgetTester tester) => tester.widget<TextEditorField>(editor).controller;
  bool? closedWith;

  Future<void> open(WidgetTester tester, String name) async {
    closedWith = null;
    final entry = FileEntry(name: name, path: at(name), isDirectory: false);
    unawaited(
      showTextEditor(rootNavigatorKey.currentContext!, const LocalFileSource(), entry).then((r) => closedWith = r),
    );
    await settle(tester);
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key, {LogicalKeyboardKey? hold}) async {
    if (hold != null) await tester.sendKeyDownEvent(hold);
    await tester.sendKeyEvent(key);
    if (hold != null) await tester.sendKeyUpEvent(hold);
    await settle(tester);
  }

  Future<void> tap(WidgetTester tester, String label) async {
    await tester.tap(find.text(label).last);
    await settle(tester);
  }

  void testApp(
    String name,
    Future<void> Function(WidgetTester tester, TestEnv env) run, {
    Size size = const Size(1360, 860),
    bool phone = false,
    AppSettings settings = const AppSettings(),
    Future<void> Function(TestEnv env)? before,
  }) => testWidgets(
    name,
    (tester) async {
      final env = await pumpApp(tester, size: size, settings: settings, before: before);
      await run(tester, env);
      await finish(tester, env);
    },
    variant: TargetPlatformVariant.only(phone ? TargetPlatform.android : TargetPlatform.linux),
    skip: Platform.isWindows,
  );

  testApp('typing marks it modified, Ctrl+S saves with the file\'s own line ends', (tester, env) async {
    File(at('a.ini')).writeAsBytesSync([0xEF, 0xBB, 0xBF, ...utf8.encode('one\r\ntwo\r\n')]);
    await open(tester, 'a.ini');
    expect(text(tester).text, 'one\ntwo\n');
    expect(find.text('CRLF'), findsOneWidget);
    expect(find.text('UTF-8 with BOM'), findsOneWidget);
    expect(modified, findsNothing);

    await tester.enterText(body, 'one\ntwo\nthree');
    await settle(tester);
    expect(modified, findsOneWidget);
    expect(find.text('Line 3, column 6'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.control);
    expect(modified, findsNothing);
    expect(File(at('a.ini')).readAsBytesSync(), [0xEF, 0xBB, 0xBF, ...utf8.encode('one\r\ntwo\r\nthree')]);

    // Nothing left to ask about.
    await press(tester, LogicalKeyboardKey.escape);
    expect(editor, findsNothing);
    expect(closedWith, isTrue);
  });

  testApp('undo and redo, and undoing everything is no change', (tester, env) async {
    File(at('a')).writeAsStringSync('start');
    await open(tester, 'a');
    await tester.enterText(body, 'start, more');
    await tester.pump(const Duration(seconds: 1));
    await press(tester, LogicalKeyboardKey.keyZ, hold: LogicalKeyboardKey.control);
    expect(text(tester).text, 'start');
    expect(modified, findsNothing);
    await tester.tap(find.bySemanticsLabel(RegExp('^Redo')));
    await settle(tester);
    expect(text(tester).text, 'start, more');
    expect(modified, findsOneWidget);
  });

  testApp('Tab types a tab, Shift+Tab leaves, and pasted line ends are plain', (tester, env) async {
    File(at('Makefile')).writeAsStringSync('all:\n');
    await open(tester, 'Makefile');
    text(tester).selection = const TextSelection.collapsed(offset: 5);
    await press(tester, LogicalKeyboardKey.tab);
    expect(text(tester).text, 'all:\n\t');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => switch (call.method) {
        'Clipboard.getData' => {'text': 'x\r\ny\rz'},
        'Clipboard.hasStrings' => {'value': true},
        _ => null,
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await press(tester, LogicalKeyboardKey.keyV, hold: LogicalKeyboardKey.control);
    expect(text(tester).text, 'all:\n\tx\ny\nz');
    expect(text(tester).selection, const TextSelection.collapsed(offset: 11));
    final field = tester.widget<TextEditorField>(editor).focusNode;
    expect(field.hasFocus, isTrue);
    await press(tester, LogicalKeyboardKey.tab, hold: LogicalKeyboardKey.shift);
    expect(field.hasFocus, isFalse);
  });

  testApp('closing with changes asks: cancel, save or not', (tester, env) async {
    File(at('a')).writeAsStringSync('old');
    await open(tester, 'a');
    await tester.enterText(body, 'new');
    await settle(tester);
    await tester.tap(find.bySemanticsLabel('Close'));
    await settle(tester);
    expect(find.text('Save changes to "a"?'), findsOneWidget);
    await tap(tester, 'Cancel');
    expect(text(tester).text, 'new');
    // A click beside the editor does nothing.
    await tester.tapAt(const Offset(4, 400));
    await settle(tester);
    expect(editor, findsOneWidget);
    await press(tester, LogicalKeyboardKey.escape);
    await tap(tester, 'Don\'t save');
    expect((closedWith, read('a')), (false, 'old'));

    await open(tester, 'a');
    await tester.enterText(body, 'new');
    await settle(tester);
    await press(tester, LogicalKeyboardKey.escape);
    await tap(tester, 'Save');
    await until(tester, () => closedWith != null, 'closed');
    expect((closedWith, read('a')), (true, 'new'));
  });

  testApp('a file changed meanwhile: cancel, reload, save as, overwrite', (tester, env) async {
    File(at('a')).writeAsStringSync('old');
    File(at('taken')).writeAsStringSync('taken');
    await open(tester, 'a');
    Future<void> clash(String theirs, String choice) async {
      File(at('a')).writeAsStringSync(theirs);
      await press(tester, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.control);
      expect(find.text('The file changed on this computer'), findsOneWidget);
      expect(read('a'), theirs);
      await tap(tester, choice);
    }

    await tester.enterText(body, 'mine');
    await clash('hers', 'Cancel');
    expect((text(tester).text, read('a')), ('mine', 'hers'));
    expect(modified, findsOneWidget);

    await clash('hers 2', 'Reload');
    expect(text(tester).text, 'hers 2');
    expect(modified, findsNothing);

    await tester.pump(const Duration(seconds: 1));
    await tester.enterText(body, 'mine');
    await clash('hers 3', 'Save as…');
    await tester.enterText(find.byType(TextField).last, 'taken');
    await tap(tester, 'Save');
    expect(find.textContaining('taken already exists'), findsOneWidget);
    expect((text(tester).text, read('taken')), ('mine', 'taken'));
    await clash('hers 4', 'Save as…');
    await tester.enterText(find.byType(TextField).last, 'mine.txt');
    await tap(tester, 'Save');
    expect((read('mine.txt'), read('a')), ('mine', 'hers 4'));
    expect(modified, findsNothing);
    expect(find.text('mine.txt'), findsOneWidget, reason: 'the editor goes on with the new file');

    await tester.enterText(body, 'more');
    File(at('mine.txt')).writeAsStringSync('hers');
    await press(tester, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.control);
    await tap(tester, 'Overwrite');
    await until(tester, () => read('mine.txt') == 'more', 'overwritten');
    await until(tester, () => modified.evaluate().isEmpty, 'saved');
  });

  testApp('what is typed while the closing save runs is not lost', (tester, env) async {
    File(at('a')).writeAsStringSync('old');
    await open(tester, 'a');
    await tester.enterText(body, 'new');
    await settle(tester);
    await press(tester, LogicalKeyboardKey.escape);
    await tester.tap(find.text('Save').last);
    for (var i = 0; i < 200 && find.text('Saving…').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 5));
    }
    expect(find.text('Saving…'), findsOneWidget);
    text(tester).text = 'new and more';
    await settle(tester);
    expect(closedWith, isNull);
    expect((read('a'), text(tester).text), ('new', 'new and more'));
    expect(modified, findsOneWidget);
  });

  testApp('closing with Save while a save runs saves what was typed since', (tester, env) async {
    File(at('a')).writeAsStringSync('old');
    await open(tester, 'a');
    await tester.enterText(body, 'new');
    await settle(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await tester.pump();
    text(tester).text = 'newer';
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    // No real time passes here, so the first save is still under way.
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('Saving…'), findsOneWidget);
    await tester.tap(find.text('Save').last);
    await until(tester, () => closedWith != null, 'closed');
    expect((closedWith, read('a')), (true, 'newer'));
  });

  testApp('find looks again in a text that was reloaded', (tester, env) async {
    File(at('a')).writeAsStringSync('${'x' * 500} port');
    await open(tester, 'a');
    await press(tester, LogicalKeyboardKey.keyF, hold: LogicalKeyboardKey.control);
    await tester.enterText(find.byType(TextField).at(find.byType(TextField).evaluate().length - 2), 'port');
    await settle(tester);
    text(tester).text = '${text(tester).text}!';
    File(at('a')).writeAsStringSync('a port');
    await press(tester, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.control);
    await tap(tester, 'Reload');
    await press(tester, LogicalKeyboardKey.f3);
    expect(tester.takeException(), isNull);
    expect(text(tester).selection, const TextSelection(baseOffset: 2, extentOffset: 6));
  });

  testApp('a refused save says why and keeps the text', (tester, env) async {
    File(at('a')).writeAsStringSync('old');
    Process.runSync('chmod', ['444', at('a')]);
    await open(tester, 'a');
    expect(find.textContaining('This file is read-only.'), findsOneWidget);
    await tester.enterText(body, 'new');
    await press(tester, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.control);
    expect(find.textContaining('Not saved: a is read-only'), findsOneWidget);
    expect((text(tester).text, read('a')), ('new', 'old'));
    expect(modified, findsOneWidget);
    // Nothing of a file on this computer goes into the activity history.
    final recorded = await tester.runAsync(() => env.activity.query(const ActivityFilter()));
    expect(recorded!.where((e) => e.action == 'edit'), isEmpty);
  });

  testApp('hard links: asked once, then written in place', (tester, env) async {
    File(at('a')).writeAsStringSync('old');
    Process.runSync('ln', [at('a'), at('b')]);
    await open(tester, 'a');
    for (final next in ['one', 'two']) {
      await tester.enterText(body, next);
      await press(tester, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.control);
      if (next == 'one') {
        expect(find.text('Write in place?'), findsOneWidget);
        expect(read('a'), 'old');
        await tap(tester, 'Write in place');
      }
      await until(tester, () => modified.evaluate().isEmpty, 'saved');
      expect((read('a'), read('b')), (next, next));
    }
  });

  testApp('find goes from match to match, whatever the letter case', (tester, env) async {
    File(at('a')).writeAsStringSync('${'line\n' * 200}Port 1\nport 2\nPORT 3\n');
    await open(tester, 'a');
    await press(tester, LogicalKeyboardKey.keyF, hold: LogicalKeyboardKey.control);
    expect(tester.widget<TextEditorField>(editor).focusNode.hasFocus, isFalse, reason: 'typing goes to the find bar');
    final query = find.byType(TextField).at(find.byType(TextField).evaluate().length - 2);
    await tester.enterText(query, 'port');
    await settle(tester);
    expect(find.text('1 of 3'), findsOneWidget);
    final scroll = tester.state<EditableTextState>(find.descendant(of: editor, matching: find.byType(EditableText)));
    expect(scroll.widget.scrollController!.offset, greaterThan(0), reason: 'the match is on screen');
    await press(tester, LogicalKeyboardKey.f3);
    await press(tester, LogicalKeyboardKey.f3);
    expect(find.text('3 of 3'), findsOneWidget);
    expect(text(tester).selection.textInside(text(tester).text), 'PORT');
    await press(tester, LogicalKeyboardKey.f3);
    expect(find.text('1 of 3'), findsOneWidget, reason: 'and round again');
    await press(tester, LogicalKeyboardKey.f3, hold: LogicalKeyboardKey.shift);
    expect(find.text('3 of 3'), findsOneWidget);
    await tester.enterText(query, 'p.rt');
    await settle(tester);
    expect(find.text('Not found'), findsOneWidget, reason: 'plain text, no pattern');
    await press(tester, LogicalKeyboardKey.escape);
    expect(editor, findsOneWidget, reason: 'only the find bar closes');
    expect(find.text('Not found'), findsNothing);
  });

  testApp('line numbers stay beside their lines, and go when lines wrap', (tester, env) async {
    File(at('a')).writeAsStringSync([for (var i = 0; i < 3000; i++) i % 7 == 0 ? '日本 é $i' : 'line $i'].join('\n'));
    await open(tester, 'a');
    LineNumberPainter? numbers() => [
      for (final w in tester.widgetList<CustomPaint>(find.descendant(of: editor, matching: find.byType(CustomPaint))))
        if (w.painter case final LineNumberPainter painter) painter,
    ].firstOrNull;
    final painter = numbers()!;
    expect(painter.lines, 3000);
    RenderEditable render() => tester
        .state<EditableTextState>(find.descendant(of: editor, matching: find.byType(EditableText)))
        .renderEditable;
    double top(int line) => render()
        .getBoxesForSelection(
          TextSelection(
            baseOffset: text(tester).text.indexOf('line $line'),
            extentOffset: text(tester).text.indexOf('line $line') + 1,
          ),
        )
        .single
        .top;
    expect(top(2999) - top(1), closeTo(2998 * painter.lineHeight, 1), reason: 'no drift over 3000 lines');

    await tester.tap(find.bySemanticsLabel('Wrap long lines'));
    await settle(tester);
    expect(numbers(), isNull);
  });

  testApp('a very long line is wrapped whatever was chosen', (tester, env) async {
    File(at('min.js')).writeAsStringSync('a b ' * 5000);
    await open(tester, 'min.js');
    final width = tester.getSize(find.descendant(of: editor, matching: find.byType(EditableText))).width;
    expect(width, lessThan(1100));
  });

  testApp('going to another page keeps the editor and its text', (tester, env) async {
    File(at('a')).writeAsStringSync('old');
    await open(tester, 'a');
    await tester.enterText(body, 'new');
    await settle(tester);
    for (final to in ['/settings', '/terminal', '/sftp']) {
      GoRouter.of(rootNavigatorKey.currentContext!).go(to);
      await settle(tester);
      expect(text(tester).text, 'new', reason: to);
    }
  });

  testApp('quitting asks while there are changes, and only then', (tester, env) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('window_manager'),
      (_) async => null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('window_manager'), null),
    );
    File(at('a')).writeAsStringSync('old');
    await open(tester, 'a');
    await tester.enterText(body, 'new');
    await settle(tester);
    AppExitResponse? answer;
    Future<void> quit() async {
      answer = null;
      unawaited(tester.binding.handleRequestAppExit().then((r) => answer = r));
      await settle(tester);
    }

    await quit();
    expect(answer, isNull);
    expect(find.text('Your changes to "a" will be lost.'), findsOneWidget);
    // Asked once, however often the window is closed.
    final second = tester.binding.handleRequestAppExit();
    await settle(tester);
    expect(await second, AppExitResponse.cancel);
    expect(find.text('Your changes to "a" will be lost.'), findsOneWidget);
    await tap(tester, 'Cancel');
    expect(answer, AppExitResponse.cancel);
    expect(text(tester).text, 'new');

    await quit();
    await tap(tester, 'Quit without saving');
    await tester.pump(const Duration(seconds: 2));
    await settle(tester);
    expect(answer, AppExitResponse.exit);

    await press(tester, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.control);
    expect(modified, findsNothing);
    await quit();
    await tester.pump(const Duration(seconds: 2));
    await settle(tester);
    expect(answer, AppExitResponse.exit, reason: 'saved: nothing to ask');
  });

  testApp(
    'the app lock covers the editor, which is as it was after unlocking',
    (tester, env) async {
      final locked = find.textContaining('is locked');
      Future<void> unlock() async {
        await tester.enterText(find.byType(TextField).last, 'open sesame');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await waitFor(tester, () => locked.evaluate().isEmpty);
        await settle(tester);
      }

      await unlock();
      File(at('a')).writeAsStringSync('old');
      await open(tester, 'a');
      await tester.enterText(body, 'top secret');
      await settle(tester);
      ProviderScope.containerOf(rootNavigatorKey.currentContext!).read(appLockProvider.notifier).lock();
      await settle(tester);
      expect(locked, findsOneWidget);
      expect(editor.hitTestable(), findsNothing);
      expect(editor, findsNothing, reason: 'not drawn');
      expect(find.bySemanticsLabel(RegExp('top secret')), findsNothing);
      await press(tester, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.control);
      expect(read('a'), 'old', reason: 'its keys do nothing');

      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.textContaining('Save changes to', skipOffstage: false), findsNothing, reason: 'nor does Back');

      // Quitting would lose the text: the question waits behind the lock.
      AppExitResponse? answer;
      unawaited(tester.binding.handleRequestAppExit().then((r) => answer = r));
      await settle(tester);
      expect(answer, isNull);
      expect(find.textContaining('Unlock to save them or quit.'), findsOneWidget);
      await unlock();
      await tap(tester, 'Cancel');
      expect(answer, AppExitResponse.cancel);
      expect(text(tester).text, 'top secret');
    },
    settings: const AppSettings(appLockEnabled: true),
    before: (env) => AppLockVault(env.secrets).setPassphrase('open sesame'),
  );

  testApp(
    'on a phone it takes the whole screen, wraps lines, and Back asks',
    (tester, env) async {
      File(at('a-file-with-a-rather-long-name-for-a-phone.conf')).writeAsStringSync('some text ' * 40);
      await open(tester, 'a-file-with-a-rather-long-name-for-a-phone.conf');
      expect(tester.getSize(editor).width, 360);
      await tester.enterText(body, 'new');
      await settle(tester);
      await tester.tap(find.bySemanticsLabel(RegExp('^Find')));
      await settle(tester);
      expectNoOverflow(tester);
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(find.textContaining('Save changes to'), findsOneWidget);
      expectNoOverflow(tester);
      await tap(tester, 'Don\'t save');
      expect(closedWith, isFalse);

      await open(tester, 'a-file-with-a-rather-long-name-for-a-phone.conf');
      await tester.enterText(body, 'new');
      await settle(tester);
      await tap(tester, 'Save');
      await until(tester, () => modified.evaluate().isEmpty, 'saved');
      await tester.binding.handlePopRoute();
      await settle(tester);
      expect(closedWith, isTrue, reason: 'Back tells the list to read the folder again');
    },
    size: const Size(360, 640),
    phone: true,
  );

  group('in the file list', () {
    testWidgets(
      'Edit is offered for text files, F4 opens one, and others are shown with the reason',
      (tester) async {
        final env = TestEnv();
        File(at('app.conf')).writeAsStringSync('old');
        File(at('big.log')).writeAsStringSync('x\n' * (TextContent.maxBytes ~/ 2 + 1));
        File(at('latin.txt')).writeAsBytesSync(latin1.encode('grün'));
        await tester.pumpWidget(
          ProviderScope(
            overrides: [databaseProvider.overrideWithValue(env.db), secretStoreProvider.overrideWithValue(env.secrets)],
            child: ShadcnApp(
              theme: AppTheme.build(const AppSettings(), Brightness.dark),
              home: Scaffold(
                child: FilePane(
                  title: 'Local',
                  source: LocalFileSource(startPath: dir.path),
                  onTransfer: (_) async {},
                ),
              ),
            ),
          ),
        );
        await settle(tester);
        Future<void> menu(String row) async {
          await tester.tap(find.text(row), buttons: kSecondaryButton);
          await tester.pump(const Duration(milliseconds: 300));
        }

        await menu('big.log');
        expect(find.text('Preview'), findsOneWidget);
        expect(find.text('Edit'), findsNothing);
        await tester.tapAt(const Offset(790, 590));
        await settle(tester);

        await menu('app.conf');
        await tester.tap(find.text('Edit'));
        await settle(tester);
        await tester.enterText(body, 'new and longer');
        await press(tester, LogicalKeyboardKey.keyS, hold: LogicalKeyboardKey.control);
        await press(tester, LogicalKeyboardKey.escape);
        expect(read('app.conf'), 'new and longer');
        expect(find.text('14 B'), findsOneWidget, reason: 'the list was read again');

        for (final (name, why) in [('latin.txt', 'not valid UTF-8'), ('big.log', 'larger than')]) {
          await tester.tap(find.text(name));
          await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
          await press(tester, LogicalKeyboardKey.f4);
          expect(editor, findsNothing, reason: name);
          expect(find.descendant(of: find.byType(NoticePanel), matching: find.textContaining(why)), findsOneWidget);
          await tap(tester, 'Close');
        }
        expect(File(at('latin.txt')).readAsBytesSync(), latin1.encode('grün'));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 16));
        await tester.runAsync(env.dispose);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
      skip: Platform.isWindows,
    );
  });
}
