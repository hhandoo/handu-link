import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart' show kDoubleTapTimeout, kSecondaryButton;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/app/theme/app_theme.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/file_operations.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/directory_size.dart';
import 'package:handu_link/features/sftp/ui/directory_size_panel.dart';
import 'package:handu_link/features/sftp/ui/file_pane.dart';
import 'package:handu_link/features/sftp/ui/path_bar.dart';
import 'package:handu_link/shared/dialogs/app_dialogs.dart';
import 'package:handu_link/shared/widgets/common.dart';
import 'package:handu_link/shared/widgets/responsive.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../support/app_harness.dart' show expectNoOverflow;
import '../support/fonts.dart';
import '../support/test_env.dart';

/// The file list over real folders on this computer.
void main() {
  setUpAll(loadAppFonts);

  late Directory dir;
  late TestEnv env;
  setUp(() {
    dir = Directory(Directory.systemTemp.createTempSync('pane-').resolveSymbolicLinksSync());
    env = TestEnv();
  });

  String at(String name) => p.join(dir.path, name);
  void write(String name, [String text = 'x']) => File(at(name))
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  /// Files are read for real, one answer at a time: goes on until the pane
  /// has nothing left to wait for.
  Future<void> settle(WidgetTester tester) async {
    bool busy() =>
        find.byType(LoadingState).evaluate().isNotEmpty || find.byType(LinearProgressIndicator).evaluate().isNotEmpty;
    for (var i = 0, quiet = 0; i < 1500 && quiet < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump(const Duration(milliseconds: 10));
      quiet = busy() ? 0 : quiet + 1;
    }
  }

  /// Desktop unless [size] is a phone's; the platform follows the test.
  Future<ProviderContainer> pump(
    WidgetTester tester, {
    FileSource? source,
    Size size = const Size(1000, 600),
    double scale = 1,
    double? width,
    ValueNotifier<int>? token,
    ValueNotifier<bool>? shown,
    ValueNotifier<FileSource>? sources,
  }) async {
    tester.view
      ..physicalSize = size
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final src = source ?? LocalFileSource(startPath: dir.path);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [databaseProvider.overrideWithValue(env.db), secretStoreProvider.overrideWithValue(env.secrets)],
        child: ShadcnApp(
          theme: AppTheme.build(const AppSettings(), Brightness.dark),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            child: ListenableBuilder(
              listenable: Listenable.merge([?token, ?shown, ?sources]),
              builder: (_, _) => shown?.value == false
                  ? const SizedBox.shrink()
                  : Align(
                      alignment: Alignment.topLeft,
                      child: SizedBox(
                        width: width,
                        child: FilePane(
                          title: 'Local',
                          source: sources?.value ?? src,
                          refreshToken: token?.value ?? 0,
                          transferLabel: 'Upload',
                          onTransfer: (_) async {},
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    return ProviderScope.containerOf(tester.element(find.byType(Scaffold)));
  }

  void testPane(String name, Future<void> Function(WidgetTester tester) body, {bool phone = false}) => testWidgets(
    name,
    (tester) async {
      await body(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
      await tester.runAsync(() async {
        await env.dispose();
        dir.deleteSync(recursive: true);
      });
    },
    variant: TargetPlatformVariant.only(phone ? TargetPlatform.android : TargetPlatform.linux),
    skip: Platform.isWindows,
  );

  FilePaneState pane(WidgetTester tester) => tester.state<FilePaneState>(find.byType(FilePane));
  List<String> selected(WidgetTester tester) => [for (final e in pane(tester).selection) e.name];

  /// Names in the order they are drawn.
  List<String> rows(WidgetTester tester, List<String> names) =>
      names.where((n) => find.text(n).evaluate().isNotEmpty).toList()
        ..sort((a, b) => tester.getTopLeft(find.text(a)).dy.compareTo(tester.getTopLeft(find.text(b)).dy));

  Future<void> click(WidgetTester tester, String name) async {
    await tester.tap(find.text(name));
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
  }

  Future<void> keys(WidgetTester tester, LogicalKeyboardKey key, {LogicalKeyboardKey? hold}) async {
    if (hold != null) await tester.sendKeyDownEvent(hold);
    await tester.sendKeyEvent(key);
    if (hold != null) await tester.sendKeyUpEvent(hold);
    await tester.pump();
  }

  Future<void> menu(WidgetTester tester, String row, String item) async {
    await tester.tap(find.text(row), buttons: kSecondaryButton);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text(item));
    await settle(tester);
  }

  Finder inDialog(Finder f) => find.descendant(of: find.byType(AppDialog), matching: f);

  testPane('the folders on the way are buttons, and Back and Forward go over the same ground', (tester) async {
    write('one/two/three/deep.txt');
    await pump(tester);
    Future<void> enter(String name) async {
      await click(tester, name);
      await keys(tester, LogicalKeyboardKey.enter);
      await settle(tester);
    }

    await enter('one');
    await enter('two');
    await enter('three');
    expect(pane(tester).currentDir, at('one/two/three'));
    final crumbs = [for (final c in pathCrumbs(const LocalFileSource(), pane(tester).currentDir!)) c.path];
    expect(crumbs.first, '/');
    expect(crumbs.last, at('one/two/three'));

    await tester.tap(find.bySemanticsLabel('Open one'));
    await settle(tester);
    expect(pane(tester).currentDir, at('one'));
    await tester.tap(find.byIcon(LucideIcons.arrowLeft));
    await settle(tester);
    expect(pane(tester).currentDir, at('one/two/three'));
    await keys(tester, LogicalKeyboardKey.arrowLeft, hold: LogicalKeyboardKey.altLeft);
    await settle(tester);
    expect(pane(tester).currentDir, at('one/two'));
    expect(selected(tester), ['three'], reason: 'the folder come from is selected');
    await tester.tap(find.byIcon(LucideIcons.arrowRight));
    await settle(tester);
    expect(pane(tester).currentDir, at('one/two/three'));

    await click(tester, 'deep.txt');
    await keys(tester, LogicalKeyboardKey.backspace);
    await settle(tester);
    expect(pane(tester).currentDir, at('one/two'));
    expect(selected(tester), ['three']);
    await tester.tap(find.byIcon(LucideIcons.arrowRight));
    await settle(tester);
    expect(pane(tester).currentDir, at('one/two'), reason: 'going elsewhere ends Forward');
  });

  testPane('a path is typed in peace, and one that does not open says so over the list', (tester) async {
    write('a.txt');
    write('sub/b.txt');
    final token = ValueNotifier(0);
    await pump(tester, token: token);
    await tester.tap(find.byIcon(LucideIcons.pencilLine));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'su');
    token.value++; // A transfer finishes: the folder is read again.
    await settle(tester);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, 'su');
    await tester.enterText(find.byType(TextField), 'sub');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(pane(tester).currentDir, at('sub'), reason: 'from the folder on show');

    await tester.tap(find.byIcon(LucideIcons.pencilLine));
    await tester.pump();
    await tester.enterText(find.byType(TextField), at('nope'));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.byType(ErrorPanel), findsOneWidget);
    expect(find.textContaining('nope'), findsWidgets);
    expect(find.text('b.txt'), findsOneWidget, reason: 'the folder on show stays');
    expect(pane(tester).currentDir, at('sub'));

    Directory(at('nope')).createSync();
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(find.byType(ErrorPanel), findsNothing);
    expect(pane(tester).currentDir, at('nope'));
    expect(find.text('Empty folder'), findsOneWidget);
  });

  testPane('the headings sort, and the order is remembered', (tester) async {
    write('file10.txt', 'x' * 5);
    write('file2.log', 'x' * 50);
    write('B.txt', 'x' * 500);
    Directory(at('zoo')).createSync();
    const names = ['file10.txt', 'file2.log', 'B.txt', 'zoo'];
    final container = await pump(tester);
    expect(rows(tester, names), ['zoo', 'B.txt', 'file2.log', 'file10.txt']);
    await tester.tap(find.text('Size'));
    await tester.pump();
    expect(rows(tester, names), ['zoo', 'file10.txt', 'file2.log', 'B.txt']);
    await tester.tap(find.text('Size'));
    await settle(tester);
    expect(rows(tester, names), ['zoo', 'B.txt', 'file2.log', 'file10.txt']);
    final settings = container.read(settingsProvider);
    expect((settings.fileSortKey, settings.fileSortDescending), (FileSortKey.size, true));
  });

  testPane('typing in the filter narrows the folder, and only what is shown is acted on', (tester) async {
    for (final n in ['app.log', 'App2.log', 'notes.txt', '.app-hidden']) {
      write(n);
    }
    await pump(tester);
    await click(tester, 'notes.txt');
    await keys(tester, LogicalKeyboardKey.keyA, hold: LogicalKeyboardKey.controlLeft);
    expect(selected(tester), hasLength(3));
    await keys(tester, LogicalKeyboardKey.keyF, hold: LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'APP');
    await tester.pump();
    expect(rows(tester, ['app.log', 'App2.log', 'notes.txt', '.app-hidden']), ['app.log', 'App2.log']);
    expect(selected(tester), ['app.log', 'App2.log']);
    await tester.enterText(find.byType(TextField), 'zzz');
    await tester.pump();
    expect(find.text('No names match the filter'), findsOneWidget);
    await keys(tester, LogicalKeyboardKey.escape);
    expect(find.byType(TextField), findsNothing);
    expect(find.text('notes.txt'), findsOneWidget);
  });

  testPane('the keyboard moves, extends and scrolls the list', (tester) async {
    for (var i = 1; i <= 100; i++) {
      write('f$i.txt');
    }
    final token = ValueNotifier(0);
    await pump(tester, token: token);
    await click(tester, 'f1.txt');
    await keys(tester, LogicalKeyboardKey.arrowDown);
    expect(selected(tester), ['f2.txt']);
    await keys(tester, LogicalKeyboardKey.arrowDown, hold: LogicalKeyboardKey.shiftLeft);
    await keys(tester, LogicalKeyboardKey.arrowDown, hold: LogicalKeyboardKey.shiftLeft);
    expect(selected(tester), ['f2.txt', 'f3.txt', 'f4.txt']);
    await keys(tester, LogicalKeyboardKey.arrowUp, hold: LogicalKeyboardKey.shiftLeft);
    expect(selected(tester), ['f2.txt', 'f3.txt']);

    // Held down, it goes on, and the row stays in view.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowDown);
    for (var i = 0; i < 40; i++) {
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowDown);
    }
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(selected(tester), ['f44.txt']);
    expect(find.text('f44.txt').hitTestable(), findsOneWidget);

    await keys(tester, LogicalKeyboardKey.end);
    expect(selected(tester), ['f100.txt']);
    expect(find.text('f100.txt').hitTestable(), findsOneWidget);
    await keys(tester, LogicalKeyboardKey.pageUp);
    expect(selected(tester).single, isNot('f100.txt'));
    await keys(tester, LogicalKeyboardKey.home, hold: LogicalKeyboardKey.shiftLeft);
    expect(selected(tester).first, 'f1.txt');
    await keys(tester, LogicalKeyboardKey.home);
    expect(selected(tester), ['f1.txt']);
    expect(find.text('f1.txt').hitTestable(), findsOneWidget);

    // The place is a file, not a row number: rows that come in above it do
    // not move it.
    await keys(tester, LogicalKeyboardKey.arrowDown);
    write('a.txt');
    write('b.txt');
    token.value++;
    await settle(tester);
    await keys(tester, LogicalKeyboardKey.arrowDown);
    expect(selected(tester), ['f3.txt']);
  });

  testPane('F2 renames, and the renamed file stays selected', (tester) async {
    write('a.txt');
    write('z.txt');
    await pump(tester);
    await click(tester, 'a.txt');
    await keys(tester, LogicalKeyboardKey.f2);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(inDialog(find.byType(TextField)), 'zz.txt');
    await tester.tap(inDialog(find.text('Rename')).last);
    await settle(tester);
    expect(File(at('zz.txt')).existsSync(), isTrue);
    expect(selected(tester), ['zz.txt']);
  });

  testPane('new file: an empty one, and never over another', (tester) async {
    write('there.txt', 'kept');
    await pump(tester);
    for (final name in ['new.txt', 'there.txt']) {
      await tester.tap(find.byIcon(LucideIcons.ellipsis));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('New file…'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(inDialog(find.byType(TextField)), name);
      await tester.tap(inDialog(find.text('Create')));
      await settle(tester);
    }
    expect(File(at('new.txt')).readAsStringSync(), '');
    expect(File(at('there.txt')).readAsStringSync(), 'kept');
    expect(find.text('there.txt already exists.'), findsOneWidget);
  });

  testPane('permissions: the boxes and the number follow each other', (tester) async {
    write('run.sh');
    Process.runSync('chmod', ['644', at('run.sh')]);
    await pump(tester);
    await menu(tester, 'run.sh', 'Permissions…');
    Finder octal() => inDialog(find.byType(TextField));
    String typed() => tester.widget<TextField>(octal()).controller!.text;
    expect(typed(), '644');
    await tester.tap(find.bySemanticsLabel('Owner, execute'));
    await tester.pump();
    expect(typed(), '744');
    await tester.tap(find.text('Run as owner (setuid)'));
    await tester.pump();
    expect(typed(), '4744');
    expect(find.text('rwsr--r--'), findsOneWidget);
    await tester.enterText(octal(), '99');
    await tester.pump();
    expect(find.text('Enter three or four digits from 0 to 7.'), findsOneWidget);
    expect(tester.widget<PrimaryButton>(inDialog(find.byType(PrimaryButton))).onPressed, isNull);
    await tester.enterText(octal(), '2750');
    await tester.pump();
    await tester.tap(inDialog(find.text('Apply')));
    await settle(tester);
    expect(FileStat.statSync(at('run.sh')).mode & 0xFFF, int.parse('2750', radix: 8));
  });

  testPane('permissions of a folder with its contents: folders and files apart, links left alone', (tester) async {
    write('tree/a.txt');
    write('outside.txt');
    Process.runSync('chmod', ['600', at('outside.txt')]);
    Process.runSync('chmod', ['755', at('tree')]);
    Link(at('tree/link')).createSync(at('outside.txt'));
    await pump(tester, size: const Size(1000, 1000));
    await menu(tester, 'tree', 'Permissions…');
    await tester.tap(find.text('Also change everything inside the folders'));
    await tester.pump();
    final fields = inDialog(find.byType(TextField));
    expect(tester.widget<TextField>(fields.at(1)).controller!.text, '644', reason: 'files are not made programs');
    await tester.enterText(fields.at(0), '700');
    await tester.enterText(fields.at(1), '640');
    await tester.pump();
    await tester.tap(inDialog(find.text('Apply')));
    await settle(tester);
    int mode(String n) => FileStat.statSync(at(n)).mode & 0xFFF;
    expect(mode('tree').toRadixString(8), '700');
    expect(mode('tree/a.txt').toRadixString(8), '640');
    expect(mode('outside.txt').toRadixString(8), '600');
    expect(find.text('1 link left alone.'), findsOneWidget);
  });

  testPane('keys pressed while a dialog is open do nothing in the list below', (tester) async {
    write('a.txt');
    write('b.txt');
    await pump(tester);
    final dialogs = find.byType(AppDialog);
    for (final (open, title) in [
      (LogicalKeyboardKey.delete, 'Delete'),
      (LogicalKeyboardKey.f2, 'Rename'),
      (LogicalKeyboardKey.enter, 'a.txt'),
    ]) {
      await click(tester, 'a.txt');
      await keys(tester, open);
      await settle(tester);
      expect(dialogs, findsOneWidget, reason: title);
      for (final key in [
        LogicalKeyboardKey.delete,
        LogicalKeyboardKey.f2,
        LogicalKeyboardKey.f4,
        LogicalKeyboardKey.f5,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.home,
      ]) {
        await keys(tester, key);
        await settle(tester);
        expect(dialogs, findsOneWidget, reason: '$title, ${key.debugName}');
        expect(selected(tester), ['a.txt'], reason: '$title, ${key.debugName}');
      }
      await keys(tester, LogicalKeyboardKey.escape);
      await settle(tester);
      expect(dialogs, findsNothing, reason: title);
      expect(selected(tester), ['a.txt'], reason: 'Escape closed the dialog only');
    }
    expect(dir.listSync(), hasLength(2));
  });

  testPane('a delete names what it deletes, goes on without the pane, and its problems wait', (tester) async {
    for (final n in ['a.txt', 'b.txt', 'c.txt']) {
      write(n);
    }
    final shown = ValueNotifier(true);
    final container = await pump(tester, shown: shown);
    await click(tester, 'a.txt');
    await keys(tester, LogicalKeyboardKey.keyA, hold: LogicalKeyboardKey.controlLeft);
    await keys(tester, LogicalKeyboardKey.delete);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Delete 3 items?'), findsOneWidget);
    expect(inDialog(find.textContaining('a.txt\nb.txt\nc.txt')), findsOneWidget);
    File(at('b.txt')).deleteSync();
    await tester.tap(inDialog(find.text('Delete')));
    shown.value = false; // The user goes to another page at once.
    await settle(tester);
    expect(dir.listSync(), isEmpty);
    expect(container.read(fileOperationsProvider)['local']!.failed, 1);

    shown.value = true;
    await settle(tester);
    expect(find.text('Deleted 2 of 3 items; 1 problem.'), findsOneWidget);
    await tester.tap(find.text('Details'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(inDialog(find.text(at('b.txt'))), findsOneWidget);
    await tester.tap(inDialog(find.text('Close')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byTooltipText('Dismiss'));
    await tester.pump();
    expect(find.textContaining('1 problem'), findsNothing);
  });

  testPane('Enter previews a file: text, a picture, or why not', (tester) async {
    write('a.txt', 'first line\nsecond line');
    File(at('b.png')).writeAsBytesSync(
      base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='),
    );
    File(at('c.bin')).writeAsBytesSync([1, 0, 2]);
    await pump(tester);
    Future<void> preview(String name) async {
      await click(tester, name);
      await keys(tester, LogicalKeyboardKey.enter);
      await settle(tester);
    }

    Future<void> close() async {
      await tester.tap(inDialog(find.text('Close')));
      await settle(tester);
    }

    await preview('a.txt');
    expect(inDialog(find.text('second line')), findsOneWidget);
    await close();
    await preview('b.png');
    expect(inDialog(find.byType(RawImage)), findsOneWidget);
    expect(inDialog(find.textContaining('1 × 1 pixels')), findsOneWidget);
    await close();
    await preview('c.bin');
    expect(inDialog(find.textContaining('not text')), findsOneWidget);
    await close();
  });

  testPane('search looks below the folder and shows a result where it is', (tester) async {
    write('x/y/needle.txt');
    write('x/other.txt');
    await pump(tester);
    await tester.tap(find.byIcon(LucideIcons.ellipsis));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Search in all folders below…'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(inDialog(find.byType(TextField)), 'need');
    await tester.tap(inDialog(find.text('Search')));
    await settle(tester);
    expect(inDialog(find.text('1 result in 3 folders.')), findsOneWidget);
    await tester.tap(inDialog(find.text('needle.txt')));
    await settle(tester);
    expect(find.byType(AppDialog), findsNothing);
    expect(pane(tester).currentDir, at('x/y'));
    expect(selected(tester), ['needle.txt']);
  });

  testPane('links show their target, and a broken one says so', (tester) async {
    write('real.txt');
    Link(at('good')).createSync('real.txt');
    Link(at('bad')).createSync('gone');
    await pump(tester);
    expect(find.text('→ real.txt'), findsOneWidget);
    expect(find.text('→ gone (missing)'), findsOneWidget);
    expect(find.bySemanticsLabel('Broken link bad, to gone'), findsOneWidget);
    expect(find.textContaining('1970'), findsNothing);
  });

  testPane('narrow panes drop columns, not names', (tester) async {
    write('some-long-file-name.txt');
    await pump(tester, width: 700);
    expect(find.text('Permissions'), findsOneWidget);
    await pump(tester, width: 330);
    expect(find.text('Permissions'), findsNothing);
    expect(find.text('Modified'), findsNothing);
    expect(find.text('Size'), findsOneWidget);
    expect(tester.getSize(find.text('some-long-file-name.txt')).width, greaterThan(100));
    expectNoOverflow(tester);
  });

  testPane('a size shown from the cache is not replaced by the measurement it interrupted', (tester) async {
    write('known/a.txt', 'x' * 10);
    write('slow/b.txt', 'x' * 20);
    final source = _SlowSizes(dir.path);
    DirectorySizeResult measured() => tester.widget<DirectorySizePanel>(find.byType(DirectorySizePanel)).result;
    await pump(tester, source: source);
    await menu(tester, 'known', 'Calculate folder size');
    source.hold = Completer<void>();
    await menu(tester, 'slow', 'Calculate folder size');
    expect(measured().name, 'slow');
    await menu(tester, 'known', 'Calculate folder size');
    source.hold!.complete();
    await settle(tester);
    expect(measured().name, 'known');
    expect(measured().status, DirectorySizeStatus.complete);
  });

  testPane('holding the right button on a row opens one menu, the row\'s', (tester) async {
    write('a.txt');
    await pump(tester);
    final press = await tester.startGesture(tester.getCenter(find.text('a.txt')), buttons: kSecondaryButton);
    await tester.pump(const Duration(milliseconds: 400));
    await press.up();
    await settle(tester);
    expect(find.text('Rename…'), findsOneWidget);
    expect(find.text('Sort by'), findsNothing);
  });

  testPane('the house button goes home when the start folder is gone', (tester) async {
    write('start/a.txt');
    write('b.txt');
    await pump(tester, source: _FixedHome(at('start'), userFolder: dir.path));
    expect(pane(tester).currentDir, at('start'));
    await tester.tap(find.byIcon(LucideIcons.arrowUp));
    await settle(tester);
    Directory(at('start')).deleteSync(recursive: true);
    write('elsewhere/c.txt');
    await tester.tap(find.byIcon(LucideIcons.refreshCw));
    await settle(tester);
    await click(tester, 'elsewhere');
    await keys(tester, LogicalKeyboardKey.enter);
    await settle(tester);
    await tester.tap(find.byIcon(LucideIcons.house));
    await settle(tester);
    expect(pane(tester).currentDir, dir.path);
    expect(find.byType(ErrorPanel), findsNothing);
  });

  testPane('a new folder goes where it was asked for, although the pane has moved on', (tester) async {
    write('one/a.txt');
    write('two/b.txt');
    final source = ValueNotifier<FileSource>(LocalFileSource(startPath: at('one')));
    await pump(tester, sources: source);
    await tester.tap(find.byIcon(LucideIcons.folderPlus));
    await tester.pump(const Duration(milliseconds: 300));
    // The server that was connecting has a start folder of its own.
    source.value = LocalFileSource(startPath: at('two'));
    await settle(tester);
    await tester.enterText(inDialog(find.byType(TextField)), 'new');
    await tester.tap(inDialog(find.text('Create')));
    await settle(tester);
    expect(Directory(at('one/new')).existsSync(), isTrue);
    expect(Directory(at('two/new')).existsSync(), isFalse);
  });

  testPane('the folder menu reaches the selection without a mouse on its row', (tester) async {
    write('a.txt');
    await pump(tester);
    await click(tester, 'a.txt');
    await tester.tap(find.byIcon(LucideIcons.ellipsis));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('1 selected'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Permissions…'));
    await settle(tester);
    expect(inDialog(find.text('Permissions for a.txt')), findsOneWidget);
  });

  testPane('coming back to a pane says that a stopped delete was not finished', (tester) async {
    write('a.txt');
    write('b.txt');
    final shown = ValueNotifier(true);
    final container = await pump(tester, shown: shown);
    shown.value = false;
    await tester.pump();
    final operations = container.read(fileOperationsProvider.notifier);
    final source = LocalFileSource(startPath: dir.path);
    await tester.runAsync(
      () async => operations.run(FileOperationKind.delete, source, await source.list(dir.path), (e, run) async {
        operations.stop(source);
        return deleteTree(source, e, run);
      }),
    );
    shown.value = true;
    await settle(tester);
    expect(find.textContaining('Stopped. Deleted 1 of 2 items'), findsOneWidget);
  });

  testPane('with a finger, a folder opens although a hidden file is still selected', phone: true, (tester) async {
    write('Aria.txt');
    write('folder/in.txt');
    await pump(
      tester,
      size: const Size(400, 800),
      source: _FixedHome(dir.path, userFolder: dir.path),
    );
    await tester.tap(find.text('Aria.txt'));
    await tester.pump();
    await tester.tap(find.byTooltipText('More actions').first);
    await settle(tester);
    await tester.tap(find.text('Filter this folder'));
    await settle(tester);
    await tester.enterText(find.byType(TextField), 'fold');
    await tester.pump();
    await tester.tap(find.text('folder'));
    await settle(tester);
    expect(pane(tester).currentDir, at('folder'));
  });

  testPane('a low pane (a phone on its side) still fits an error, the filter and a selection', phone: true, (
    tester,
  ) async {
    write('a.txt');
    Directory(at('locked')).createSync();
    await pump(
      tester,
      size: const Size(640, 220),
      source: _FixedHome(dir.path, userFolder: dir.path),
    );
    await tester.tap(find.text('locked'));
    Directory(at('locked')).deleteSync();
    await settle(tester);
    expect(find.byType(ErrorPanel), findsOneWidget);
    expectNoOverflow(tester);
    pane(tester).refresh();
    await settle(tester);
    await tester.tap(find.text('a.txt'));
    await tester.pump();
    await tester.tap(find.byTooltipText('More actions').first);
    await settle(tester);
    await tester.ensureVisible(find.text('Filter this folder'));
    await tester.pump();
    await tester.tap(find.text('Filter this folder'));
    await settle(tester);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('1 selected'), findsOneWidget);
    expectNoOverflow(tester);
  });

  // The temporary folder alone has a long path on macOS.
  for (final filter in [false, true]) {
    testPane('a low pane fits an error with a long path${filter ? ' under the filter' : ''}', phone: true, (
      tester,
    ) async {
      final long = List.filled(12, 'a-long-folder-name').join('-');
      write('$long/a.txt');
      Directory(at('$long/locked')).createSync();
      await pump(
        tester,
        size: const Size(640, 220),
        source: _FixedHome(at(long), userFolder: at(long)),
      );
      if (filter) {
        await tester.tap(find.byTooltipText('More actions').first);
        await settle(tester);
        await tester.ensureVisible(find.text('Filter this folder'));
        await tester.pump();
        await tester.tap(find.text('Filter this folder'));
        await settle(tester);
      }
      Directory(at('$long/locked')).deleteSync();
      await tester.tap(find.text('locked'));
      await settle(tester);
      expect(find.byType(ErrorPanel), findsOneWidget);
      expectNoOverflow(tester);
      // What does not fit can be scrolled to.
      await tester.ensureVisible(find.text('Retry'));
      await tester.pump();
      expect(find.text('Retry').hitTestable(), findsOneWidget);
    });
  }

  for (final phone in [false, true]) {
    testPane('nothing overflows at large text on ${phone ? 'a phone' : 'a small window'}', phone: phone, (
      tester,
    ) async {
      Directory(at('folder-with-a-rather-long-name')).createSync();
      write('a.txt');
      await pump(tester, size: phone ? const Size(360, 720) : const Size(420, 640), scale: 2);
      expectNoOverflow(tester);
      for (final item in ['Permissions…', 'Rename…', 'Delete…']) {
        if (phone && item == 'Permissions…') continue; // Not offered for the app's own folder.
        await tester.tap(find.byTooltipText('More actions for folder-with-a-rather-long-name'));
        await settle(tester); // A phone's menu slides in.
        await tester.ensureVisible(find.text(item));
        await tester.pump();
        await tester.tap(find.text(item));
        await settle(tester);
        if (item == 'Permissions…') {
          await tester.ensureVisible(find.text('Also change everything inside the folders'));
          await tester.pump();
          await tester.tap(find.text('Also change everything inside the folders'));
          await tester.pump();
        }
        expect(find.byType(AppDialog), findsOneWidget, reason: item);
        expectNoOverflow(tester);
        expect(tester.takeException(), isNull, reason: item);
        await tester.tap(inDialog(find.text('Cancel')));
        await settle(tester);
      }
    });
  }
}

/// A start folder that is not checked first, as on a server.
class _FixedHome extends LocalFileSource {
  _FixedHome(String start, {required this.userFolder}) : super(startPath: start);
  final String userFolder;

  @override
  String? get root => null;
  @override
  Future<String> home() async => startPath;
  @override
  Future<String> userHome() async => userFolder;
}

/// Folders whose sizes come when the test says so.
class _SlowSizes extends LocalFileSource implements SizeWalkSource {
  _SlowSizes(String start) : super(startPath: start);
  Completer<void>? hold;

  @override
  SizeWalkSource get sizeWalker => this;
  @override
  Future<List<SizeWalkEntry>> listForSize(String dir) async {
    await hold?.future;
    return super.sizeWalker.listForSize(dir);
  }

  @override
  String join(String dir, String name) => p.join(dir, name);
}

extension on CommonFinders {
  Finder byTooltipText(String text) =>
      byWidgetPredicate((w) => (w is IconAction && w.tooltip == text) || (w is MenuIconButton && w.tooltip == text));
}
