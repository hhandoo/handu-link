// The transfers page, the conflict dialog and the indicators of the shell,
// over a queue whose transfers stand still in the state a test wants.
import 'dart:io';
import 'dart:ui' show PointerDeviceKind, Tristate;

import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/core/platform/platform_info.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/transfer_conflict.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/sftp/ui/transfer_conflicts.dart';
import 'package:handu_link/features/sftp/ui/transfer_details.dart';
import 'package:handu_link/features/sftp/ui/transfer_panel.dart';
import 'package:handu_link/features/sftp/ui/transfer_row.dart';
import 'package:handu_link/shared/dialogs/app_dialogs.dart';
import 'package:handu_link/shared/widgets/common.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../support/app_harness.dart';
import '../support/fake_transfers.dart';
import '../support/fonts.dart';
import '../support/test_env.dart';

TransferTask _running(String name, {bool upload = true}) => fakeTransfer(
  name,
  TransferStatus.running,
  upload: upload,
  megabytes: 100,
  doneMegabytes: 50,
  rate: 10,
  phase: TransferPhase.transferring,
);

TransferTask _reconnecting(String name) =>
    fakeTransfer(
        name,
        TransferStatus.interrupted,
        upload: false,
        megabytes: 10240,
        doneMegabytes: 6656,
        phase: TransferPhase.reconnecting,
        failure: TransferFailure(
          TransferFailureKind.connectionLost,
          'The connection was lost.',
          detail: 'SocketException: reset by peer',
        ),
      )
      ..reconnectAttempt = 2
      ..reconnectAttempts = 8;

TransferTask _undecided(String name, List<String> files) =>
    fakeTransfer(
        name,
        TransferStatus.paused,
        folder: true,
        megabytes: 40,
        doneMegabytes: 12,
        phase: TransferPhase.needsDecision,
        failure: TransferFailure(TransferFailureKind.exists, 'Files are at the destination already.'),
      )
      ..files = [
        for (final (i, f) in files.indexed)
          TransferFile(seq: i, path: f, size: 2048, modified: 1767000000, status: TransferFileStatus.conflict),
      ];

void main() {
  setUpAll(loadAppFonts);

  /// As on a desktop: menus open beside their button, not as sheets.
  void testPage(String name, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(name, body, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  Future<(TestEnv, FakeTransfers)> open(
    WidgetTester tester,
    List<TransferTask> tasks, {
    Size size = const Size(1280, 900),
    String location = '/transfers',
  }) async {
    final queue = FakeTransfers(tasks);
    final env = await pumpApp(
      tester,
      size: size,
      location: location,
      overrides: [transferQueueProvider.overrideWith((ref) => queue)],
    );
    return (env, queue);
  }

  Finder row(String name) => find.ancestor(of: find.text(name), matching: find.byType(TransferRow));

  /// The names of the buttons of a row, left to right.
  List<String> buttons(WidgetTester tester, String name) => [
    for (final w in tester.widgetList<OutlineButton>(
      find.descendant(of: row(name), matching: find.byType(OutlineButton)),
    ))
      (w.child as Text).data!,
    for (final w in tester.widgetList<IconAction>(find.descendant(of: row(name), matching: find.byType(IconAction))))
      w.tooltip,
  ];

  Future<void> tapAction(WidgetTester tester, String name, String action) async {
    final f = find.descendant(
      of: row(name),
      matching: find.byWidgetPredicate((w) => w is IconAction && w.tooltip == action),
    );
    await tester.ensureVisible(f);
    await tester.pump();
    await tester.tap(f);
    await settle(tester);
  }

  testPage('each state offers what makes sense in it, and nothing else', (tester) async {
    final (env, _) = await open(tester, size: const Size(1280, 1500), [
      _running('running'),
      _reconnecting('reconnecting'),
      fakeTransfer(
        'locked',
        TransferStatus.interrupted,
        phase: TransferPhase.needsAttention,
        failure: TransferFailure(TransferFailureKind.signInNeeded, 'The server asks for a password.'),
      ),
      fakeTransfer(
        'strange',
        TransferStatus.interrupted,
        phase: TransferPhase.needsAttention,
        failure: TransferFailure(TransferFailureKind.hostKey, 'The host key has changed.'),
      ),
      _undecided('undecided', ['a']),
      fakeTransfer('paused', TransferStatus.paused, megabytes: 10, doneMegabytes: 5),
      fakeTransfer('unreachable', TransferStatus.paused, megabytes: 10, canReconnect: false),
      fakeTransfer('queued', TransferStatus.queued, megabytes: 10),
      fakeTransfer(
        'failed',
        TransferStatus.failed,
        failure: TransferFailure(TransferFailureKind.permissionDenied, 'Permission denied.'),
      ),
      fakeTransfer(
        'changed',
        TransferStatus.failed,
        megabytes: 10,
        doneMegabytes: 5,
        failure: TransferFailure(TransferFailureKind.sourceChanged, 'The file changed on the server.'),
      ),
      fakeTransfer('done-up', TransferStatus.completed, megabytes: 10),
      fakeTransfer('done-down', TransferStatus.completed, upload: false, megabytes: 10),
      fakeTransfer('cancelled', TransferStatus.cancelled, megabytes: 10),
    ]);
    expect(buttons(tester, 'running'), ['Pause', 'Cancel']);
    expect(buttons(tester, 'reconnecting'), ['Reconnect now', 'Cancel']);
    expect(buttons(tester, 'locked'), ['Sign in…', 'Cancel']);
    expect(buttons(tester, 'strange'), ['Check key…', 'Cancel']);
    expect(buttons(tester, 'undecided'), ['Decide…', 'Cancel']);
    expect(buttons(tester, 'paused'), ['Resume', 'Cancel']);
    expect(buttons(tester, 'unreachable'), ['Cancel'], reason: 'no connection, and none can be made');
    expect(buttons(tester, 'queued'), ['Pause', 'Cancel']);
    expect(buttons(tester, 'failed'), ['Retry', 'Remove from the list']);
    expect(buttons(tester, 'changed'), ['Decide…', 'Remove from the list']);
    expect(buttons(tester, 'done-up'), ['Remove from the list']);
    expect(buttons(tester, 'done-down'), ['Open file', 'Open folder']);
    expect(buttons(tester, 'cancelled'), ['Retry', 'Remove from the list']);

    expect(find.text('Uploading, 50.0 MB of 100 MB'), findsOneWidget);
    expect(find.text('Connection lost at 6.5 GB of 10.0 GB. Reconnecting (try 2 of 8).'), findsOneWidget);
    expect(find.text('Paused at 5.0 MB of 10.0 MB'), findsOneWidget);
    expect(find.text('Permission denied.'), findsOneWidget);
    expectNoOverflow(tester);
    await finish(tester, env);
  });

  testPage('sections can be shown alone, count what they hold and say when they are empty', (tester) async {
    final (env, _) = await open(tester, [
      _running('one'),
      fakeTransfer('two', TransferStatus.queued),
      fakeTransfer('three', TransferStatus.failed),
    ]);
    TransferFilter filter(String label) =>
        tester.widget(find.byWidgetPredicate((w) => w is TransferFilter && w.label == label));
    expect(
      [
        for (final l in ['All', 'Active', 'Queued', 'Failed', 'Completed']) filter(l).count,
      ],
      [3, 1, 1, 1, 0],
    );
    expect(find.byWidgetPredicate((w) => w is TransferFilter && w.label == 'Cancelled'), findsNothing);
    expect(find.byType(SectionLabel), findsNWidgets(3));

    filter('Failed').onSelect();
    await tester.pump();
    expect(find.text('three'), findsOneWidget);
    expect(find.text('one'), findsNothing);
    filter('Completed').onSelect();
    await tester.pump();
    expect(find.text('No completed transfers'), findsOneWidget);

    filter('All').onSelect();
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'TW');
    await tester.pump();
    expect(find.text('two'), findsOneWidget);
    expect(find.text('one'), findsNothing);
    await tester.enterText(find.byType(TextField), 'nowhere');
    await tester.pump();
    expect(find.text('Nothing found'), findsOneWidget);
    await finish(tester, env);
  });

  testPage('without transfers the page says what will be here', (tester) async {
    final (env, _) = await open(tester, []);
    expect(find.text('No transfers'), findsOneWidget);
    expect(find.text('Pause all'), findsNothing);
    await tester.tap(find.text('Open the file browser'));
    await settle(tester);
    expect(GoRouter.of(rootNavigatorKey.currentContext!).state.uri.path, '/sftp');
    await finish(tester, env);
  });

  testPage('a row opens to its details, with what went wrong for copying', (tester) async {
    final (env, _) = await open(tester, [_reconnecting('big.iso')]);
    expect(find.text('Technical detail'), findsNothing);
    await tester.tap(find.text('big.iso'));
    await tester.pump();
    expect(find.text('web-1: /srv/data/big.iso'), findsOneWidget);
    expect(find.text('/home/me/big.iso'), findsOneWidget);
    expect(find.text('Try 2 of 8'), findsOneWidget);
    expect(find.text('SocketException: reset by peer'), findsOneWidget);

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.tap(find.byWidgetPredicate((w) => w is IconAction && w.tooltip == 'Copy technical detail'));
    await settle(tester);
    expect(copied, 'SocketException: reset by peer');
    await tester.tap(find.text('big.iso'));
    await tester.pump();
    expect(find.text('Technical detail'), findsNothing);
    await finish(tester, env);
  });

  testPage('a folder of many thousand files opens at once, with only the rows in view built', (tester) async {
    final task =
        fakeTransfer(
            'photos',
            TransferStatus.running,
            folder: true,
            megabytes: 100,
            doneMegabytes: 50,
            rate: 10,
            phase: TransferPhase.transferring,
          )
          ..filesTotal = 20000
          ..filesDone = 5
          ..files = [
            for (var i = 0; i < 20000; i++)
              TransferFile(
                seq: i,
                path: 'IMG_$i.jpg',
                size: 4096,
                transferred: i < 5 ? 4096 : (i == 5 ? 1024 : 0),
                status: i < 5
                    ? TransferFileStatus.done
                    : i == 5
                    ? TransferFileStatus.active
                    : i == 9
                    ? TransferFileStatus.failed
                    : TransferFileStatus.pending,
                note: i == 9 ? 'The server refused access.' : null,
              ),
          ];
    final (env, _) = await open(tester, [task]);
    await tester.tap(find.text('photos'));
    await tester.pump();
    expect(find.textContaining('5 of 20.0K files'), findsWidgets);
    expect(find.text('IMG_5.jpg'), findsOneWidget, reason: 'the one being copied comes first');
    expect(find.text('1.0 KB of 4.0 KB'), findsOneWidget);
    expect(find.text('Failed: The server refused access.'), findsOneWidget);
    expect(find.textContaining('IMG_').evaluate().length, lessThan(40));

    tester.widget<TransferFilter>(find.byWidgetPredicate((w) => w is TransferFilter && w.label == 'Copied')).onSelect();
    await tester.pump();
    expect(find.textContaining('IMG_'), findsNWidgets(5));
    await finish(tester, env);
  });

  group('the order of waiting transfers', () {
    List<TransferTask> three() => [
      for (final (i, n) in ['a', 'b', 'c'].indexed) fakeTransfer(n, TransferStatus.queued, position: i),
    ];
    List<String> order(FakeTransfers q) => [for (final t in q.waiting) t.name];

    testPage('is changed by dragging', (tester) async {
      final (env, q) = await open(tester, three());
      final grips = find.byIcon(LucideIcons.gripVertical);
      expect(grips, findsNWidgets(3));
      final drag = await tester.startGesture(tester.getCenter(grips.first), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 100));
      for (var i = 0; i < 8; i++) {
        await drag.moveBy(const Offset(0, 22));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await drag.up();
      await settle(tester);
      expect(order(q), ['b', 'c', 'a']);
      await finish(tester, env);
    });

    testPage('and with the keyboard, on the row that has the focus', (tester) async {
      final (env, q) = await open(tester, three());
      Focus.of(tester.element(find.text('b'))).requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      expect(order(q), ['b', 'a', 'c']);
      await finish(tester, env);
    });

    testPage('and from the menu, which leaves out what would change nothing', (tester) async {
      final (env, q) = await open(tester, three());
      await tester.tap(find.descendant(of: row('c'), matching: find.byIcon(LucideIcons.ellipsisVertical)));
      await settle(tester);
      expect(find.text('Move down'), findsNothing);
      expect(find.text('Priority'), findsOneWidget);
      await tester.tap(find.text('Move to the top'));
      await settle(tester);
      expect(order(q), ['c', 'a', 'b']);
      await finish(tester, env);
    });

    testPage('cannot be changed while a search hides some', (tester) async {
      final (env, _) = await open(tester, three());
      await tester.enterText(find.byType(TextField), 'web');
      await tester.pump();
      expect(find.byIcon(LucideIcons.gripVertical), findsNothing);
      await finish(tester, env);
    });
  });

  testPage('cancelling asks about the partial copy only when there is one', (tester) async {
    final (env, q) = await open(tester, [
      fakeTransfer('fresh', TransferStatus.paused, megabytes: 100),
      fakeTransfer('partly', TransferStatus.paused, megabytes: 100, doneMegabytes: 30),
    ]);
    await tapAction(tester, 'fresh', 'Cancel');
    expect(find.byType(AppDialog), findsNothing);
    expect(q.calls, ['cancel fresh']);

    await tapAction(tester, 'partly', 'Cancel');
    expect(find.textContaining('30.0 MB of 100 MB has arrived on the server'), findsOneWidget);
    await tester.tap(find.text('Go back'));
    await settle(tester);
    expect(q.calls, ['cancel fresh']);
    await tapAction(tester, 'partly', 'Cancel');
    await tester.tap(find.text('Keep it'));
    await settle(tester);
    await tapAction(tester, 'partly', 'Cancel');
    await tester.tap(find.text('Delete it'));
    await settle(tester);
    expect(q.calls.skip(1), ['cancelKeep partly', 'cancel partly']);
    await finish(tester, env);
  });

  testPage('cancelling an upload written straight into its file says what that costs', (tester) async {
    final task = fakeTransfer('conf', TransferStatus.paused, megabytes: 100, doneMegabytes: 30)
      ..files = [TransferFile(seq: 0, path: '', status: TransferFileStatus.active, inPlace: true)];
    final (env, q) = await open(tester, [task]);
    await tapAction(tester, 'conf', 'Cancel');
    expect(find.textContaining('stays incomplete when you cancel now'), findsOneWidget);
    expect(find.text('Keep it'), findsNothing, reason: 'nothing can go on from there');
    await tester.tap(find.text('Cancel the upload'));
    await settle(tester);
    expect(q.calls, ['cancel conf']);
    await finish(tester, env);
  });

  testPage('a source that changed can be restarted, kept or given up', (tester) async {
    final (env, q) = await open(tester, [
      fakeTransfer(
        'log.txt',
        TransferStatus.failed,
        upload: false,
        megabytes: 10,
        doneMegabytes: 5,
        failure: TransferFailure(TransferFailureKind.sourceChanged, '"log.txt" changed on the server.'),
      ),
    ]);
    Future<void> choose(String button) async {
      await tester.tap(find.text('Decide…').first);
      await settle(tester);
      expect(find.text('log.txt has changed on the server'), findsOneWidget);
      await tester.tap(find.text(button));
      await settle(tester);
    }

    await choose('Keep the partial copy');
    expect(q.calls, isEmpty);
    await choose('Restart');
    await choose('Discard it');
    expect(q.calls, ['restart log.txt', 'remove log.txt']);
    await finish(tester, env);
  });

  testPage('another server is continued on only after a question', (tester) async {
    final (env, q) = await open(tester, [
      fakeTransfer(
        'x',
        TransferStatus.interrupted,
        phase: TransferPhase.needsAttention,
        failure: TransferFailure(TransferFailureKind.serverChanged, 'This is not the server it began on.'),
      ),
    ]);
    await tester.tap(find.text('Continue…'));
    await settle(tester);
    expect(q.calls, isEmpty);
    await tester.tap(find.descendant(of: find.byType(AppDialog), matching: find.text('Continue')));
    await settle(tester);
    expect(q.calls, ['resume x']);
    await finish(tester, env);
  });

  testPage('clearing asks first when partial copies would be deleted', (tester) async {
    final (env, q) = await open(tester, [
      fakeTransfer('done', TransferStatus.completed, megabytes: 1),
      fakeTransfer('half', TransferStatus.failed, megabytes: 10, doneMegabytes: 5),
    ]);
    Future<void> clear(String what) async {
      await tester.tap(find.text('Clear'));
      await settle(tester);
      await tester.tap(find.descendant(of: find.byType(DropdownMenu), matching: find.text(what)));
      await settle(tester);
    }

    await clear('Completed');
    expect(q.calls, ['clearCompleted']);
    await clear('Failed');
    expect(q.calls, ['clearCompleted']);
    await tester.tap(find.text('Clear and delete'));
    await settle(tester);
    expect(q.calls, ['clearCompleted', 'clearFailed']);
    await finish(tester, env);
  });

  group('the conflict dialog', () {
    testPage('for the files of a folder: one choice for all, others for some', (tester) async {
      final (env, q) = await open(tester, [
        _undecided('site', ['a.html', 'b.html', 'c.html']),
      ]);
      q.existing['a.html'] = FileVersion(size: 1024, modified: DateTime(2020));
      await tester.tap(find.text('Decide…'));
      await settle(tester);
      expect(find.text('3 items are there already'), findsOneWidget);
      expect(find.textContaining('1.0 KB   2020-01-01', findRichText: true), findsOneWidget);
      expect(find.textContaining('newer', findRichText: true), findsWidgets);
      PrimaryButton go() => tester.widget(find.widgetWithText(PrimaryButton, 'Continue'));
      expect(go().onPressed, isNull, reason: 'nothing is chosen beforehand');

      Future<void> choose(Finder select, String label) async {
        await tester.tap(select);
        await settle(tester);
        await tester.tap(find.text(label).last);
        await settle(tester);
      }

      await choose(find.text('Choose what to do'), 'Skip');
      expect(go().onPressed, isNotNull);
      final selects = find.byWidgetPredicate((w) => w is Select<TransferConflictPolicy>);
      await choose(selects.at(2), 'Replace');
      await tester.tap(find.widgetWithText(PrimaryButton, 'Continue'));
      await settle(tester);
      expect(q.calls, ['decide site a.html=skip,b.html=overwrite,c.html=skip']);
      await finish(tester, env);
    });

    testPage('for one file: both versions, and continuing only where that can be right', (tester) async {
      final (env, _) = await open(tester, []);
      Future<List<TransferConflictPolicy>?> ask(int there) => askTransferConflicts(rootNavigatorKey.currentContext!, [
        TransferConflict(
          name: 'disk.img',
          incoming: FileVersion(size: 4096, modified: DateTime(2026, 3)),
          existing: FileVersion(size: there, modified: DateTime(2026, 2)),
          existingIsDirectory: false,
        ),
      ], place: 'in /srv on the server');
      final same = ask(4096);
      await settle(tester);
      expect(find.text('Continue it'), findsNothing, reason: 'nothing is missing');
      expect(find.textContaining('4.0 KB   2026-02-01', findRichText: true), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await settle(tester);
      expect(await same, isNull);

      final part = ask(1024);
      await settle(tester);
      await tester.tap(find.text('Continue it'));
      await tester.pump();
      await tester.tap(find.widgetWithText(PrimaryButton, 'Continue'));
      await settle(tester);
      expect(await part, [TransferConflictPolicy.resume]);

      final replace = ask(1024);
      await settle(tester);
      await tester.tap(find.text('Replace'));
      await tester.pump();
      await tester.tap(find.widgetWithText(DestructiveButton, 'Replace'));
      await settle(tester);
      expect(await replace, [TransferConflictPolicy.overwrite]);
      await finish(tester, env);
    });
  });

  testPage('a screen reader gets each transfer as one sentence, with its state and whether it is open', (tester) async {
    final handle = tester.ensureSemantics();
    final (env, _) = await open(tester, [
      _running('one.zip'),
      fakeTransfer('a', TransferStatus.queued, position: 1),
      fakeTransfer('b', TransferStatus.queued, position: 2),
    ]);
    final label = RegExp(r'^one\.zip, upload to web-1, Uploading, 50\.0 MB of 100 MB, 10\.0 MB/s, 5s left, 50%$');
    final node = tester.getSemantics(find.bySemanticsLabel(label)).getSemanticsData();
    expect(node.flagsCollection.isButton, isTrue);
    expect(node.flagsCollection.isExpanded, Tristate.isFalse);
    expect(node.hasAction(SemanticsAction.tap), isTrue);
    expect(find.bySemanticsLabel(RegExp('^b, .*number 2 in line')), findsOneWidget);
    expect(find.bySemanticsLabel('Pause'), findsWidgets);
    expect(find.bySemanticsLabel('More for one.zip'), findsOneWidget);
    tester.semantics.tap(find.semantics.byLabel(label));
    await tester.pump();
    expect(find.byType(TransferDetails), findsOneWidget);
    handle.dispose();
    await finish(tester, env);
  });

  testPage('everything fits a phone and a narrow window, at twice the text size too', (tester) async {
    for (final (size, scale) in [
      (const Size(360, 740), 1.0),
      (const Size(360, 740), 2.0),
      (const Size(960, 640), 1.0),
      (const Size(960, 640), 2.0),
    ]) {
      final (env, _) = await open(tester, size: size, [
        _running('a-long-name-that-does-not-fit-into-a-narrow-row-and-is-cut-short.tar.gz'),
        _reconnecting('b.iso'),
        _undecided('site', ['a.html', 'b.html']),
        fakeTransfer('c', TransferStatus.queued, megabytes: 3, position: 1)..priority = TransferPriority.high,
        fakeTransfer('d', TransferStatus.queued, megabytes: 3, position: 2),
        fakeTransfer('e', TransferStatus.completed, megabytes: 3),
      ]);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await settle(tester);
      expectNoOverflow(tester, reason: 'list at $size x$scale');
      await tester.tap(find.textContaining('a-long-name'));
      await settle(tester);
      expectNoOverflow(tester, reason: 'details at $size x$scale');
      expect(tester.takeException(), isNull);
      await finish(tester, env);
    }
  });

  testPage('the shell shows running transfers on every page and leads to them', (tester) async {
    final (env, q) = await open(tester, location: '/connections', [_running('a')]);
    expect(find.text('1 transfer, 10.0 MB/s'), findsOneWidget);
    await tester.tap(find.text('1 transfer, 10.0 MB/s'));
    await settle(tester);
    expect(GoRouter.of(rootNavigatorKey.currentContext!).state.uri.path, '/transfers');

    q.items.single
      ..status = TransferStatus.interrupted
      ..phase = TransferPhase.needsAttention
      ..failure = TransferFailure(TransferFailureKind.signInNeeded, 'Sign in.');
    q.report();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('1 transfer, 1 needs you'), findsOneWidget);
    q.items.clear();
    q.report();
    await tester.pump(const Duration(seconds: 1));
    expect(find.descendant(of: find.byType(TransferIndicator), matching: find.byType(Text)), findsNothing);
    await finish(tester, env);
  });

  testPage('a phone has an icon for them while there are any', (tester) async {
    final (env, _) = await open(tester, size: const Size(390, 844), [_running('a')], location: '/connections');
    await tester.tap(find.byType(TransferIndicator));
    await settle(tester);
    expect(GoRouter.of(rootNavigatorKey.currentContext!).state.uri.path, '/transfers');
    await finish(tester, env);
  });

  testPage('a failure is told on other pages, with a way to it', (tester) async {
    final (env, q) = await open(tester, location: '/connections', []);
    final t = fakeTransfer(
      'a.zip',
      TransferStatus.failed,
      failure: TransferFailure(TransferFailureKind.permissionDenied, 'Permission denied.'),
    );
    q.items.add(t);
    q.emit(TransferEvent(TransferEventKind.failed, t));
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    expect(find.textContaining('Upload of a.zip failed: Permission denied.'), findsOneWidget);
    await tester.tap(find.text('Show'));
    await settle(tester);
    expect(GoRouter.of(rootNavigatorKey.currentContext!).state.uri.path, '/transfers');
    expect(find.text('a.zip'), findsOneWidget);
    await finish(tester, env);
  });

  testPage('a downloaded program is run only after a question', (tester) async {
    final dir = Directory.systemTemp.createTempSync('open_local');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/report.pdf.exe')..writeAsStringSync('x');
    final launched = <String>[];
    const channel = MethodChannel('plugins.flutter.io/url_launcher_linux');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      launched.add('$call');
      return true;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final t = TransferTask(
      id: 'report.pdf.exe',
      direction: TransferDirection.download,
      localPath: file.path,
      remotePath: '/srv/report.pdf.exe',
      isDirectory: false,
      server: const TransferServer(label: 'web-1', host: 'h', port: 22, username: 'u'),
    );
    t
      ..status = TransferStatus.completed
      ..filesLoaded = true;
    final (env, _) = await open(tester, [t]);
    await tester.runAsync(() async {
      await tester.tap(find.byWidgetPredicate((w) => w is IconAction && w.tooltip == 'Open file'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await settle(tester);
    expect(find.text('Run report.pdf.exe?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(launched, isEmpty);
    await finish(tester, env);
  });

  testPage('the settings for transfers are stored, and those without effect are not shown', (tester) async {
    final (env, _) = await open(tester, size: const Size(1280, 1600), [], location: '/settings?section=sftp');
    Finder control(String title) => find.descendant(
      of: find.ancestor(of: find.text(title), matching: find.byType(SettingRow)),
      matching: find.byType(Switch),
    );
    expect(find.text('Tries before giving up'), findsOneWidget);
    await tester.tap(control('Check copies with SHA-256'));
    await settle(tester);
    await tester.tap(control('Continue when connected again'));
    await settle(tester);
    expect(find.text('Reconnect by itself'), findsNothing);
    expect(find.text('Tries before giving up'), findsNothing);
    await tester.enterText(
      find.descendant(
        of: find.ancestor(of: find.text('Uploads at once'), matching: find.byType(SettingRow)),
        matching: find.byType(TextField),
      ),
      '99',
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    final s = ProviderScope.containerOf(rootNavigatorKey.currentContext!).read(settingsProvider);
    expect((s.transferVerifyChecksum, s.transferAutoResume, s.transferMaxUploads), (true, false, 8));
    await finish(tester, env);
  });

  testPage('the figures of rows stand below each other, whatever buttons a row has', (tester) async {
    final (env, _) = await open(tester, [
      _running('running'),
      fakeTransfer('sent', TransferStatus.completed, megabytes: 2),
      fakeTransfer('got', TransferStatus.completed, upload: false, megabytes: 2),
    ]);
    expect(buttons(tester, 'sent').length, lessThan(buttons(tester, 'got').length));
    double end(String name) =>
        tester.getRect(find.descendant(of: row(name), matching: find.byType(PressableRow)).first).right;
    expect({end('running'), end('sent'), end('got')}, hasLength(1));
    await finish(tester, env);
  });

  testWidgets('on Android menus and their submenus work, and nothing offers to open files', (tester) async {
    PlatformInfo.debugIsAndroid = true;
    addTearDown(() => PlatformInfo.debugIsAndroid = null);
    final (env, q) = await open(tester, size: const Size(390, 844), [
      fakeTransfer('a', TransferStatus.queued),
      fakeTransfer('photo.jpg', TransferStatus.completed, upload: false, megabytes: 2),
    ]);
    expect(buttons(tester, 'photo.jpg'), ['Remove from the list']);
    await tester.tap(find.descendant(of: row('a'), matching: find.byIcon(LucideIcons.ellipsisVertical)));
    await settle(tester);
    expect(find.text('Copy path on this phone'), findsOneWidget);
    await tester.tap(find.text('Priority'));
    await settle(tester);
    await tester.tap(find.text('High'));
    await settle(tester);
    expect(q.calls, ['priority high a']);

    await tester.tap(find.descendant(of: find.byType(PageHeader), matching: find.byIcon(LucideIcons.ellipsisVertical)));
    await settle(tester);
    await tester.tap(find.text('Clear'));
    await settle(tester);
    await tester.tap(find.text('Completed').last);
    await settle(tester);
    expect(q.calls.last, 'clearCompleted');
    expectNoOverflow(tester);
    await finish(tester, env);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
