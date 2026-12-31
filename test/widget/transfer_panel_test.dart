import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/sftp/ui/transfer_panel.dart';
import 'package:handu_link/features/sftp/ui/transfer_row.dart';
import 'package:handu_link/shared/widgets/common.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../support/app_harness.dart';
import '../support/fake_transfers.dart';
import '../support/fonts.dart';
import '../support/test_env.dart';

/// The strip of transfers at the foot of the file browser.
void main() {
  setUpAll(loadAppFonts);

  Future<(TestEnv, FakeTransfers)> open(
    WidgetTester tester,
    List<TransferTask> tasks, {
    Size size = const Size(1280, 860),
  }) async {
    final queue = FakeTransfers(tasks);
    final env = await pumpApp(
      tester,
      size: size,
      location: '/sftp',
      overrides: [transferQueueProvider.overrideWith((ref) => queue)],
    );
    return (env, queue);
  }

  Finder inPanel(Finder f) => find.descendant(of: find.byType(TransferPanel), matching: f);

  testWidgets('one line until it is opened, then what is not done yet', (tester) async {
    final (env, _) = await open(tester, [
      fakeTransfer(
        'a.zip',
        TransferStatus.running,
        megabytes: 100,
        doneMegabytes: 50,
        rate: 10,
        phase: TransferPhase.transferring,
      ),
      fakeTransfer('b.txt', TransferStatus.failed),
      fakeTransfer('c.txt', TransferStatus.completed),
    ]);
    expect(inPanel(find.text('1 running')), findsOneWidget);
    expect(inPanel(find.text('10.0 MB/s   5s left')), findsOneWidget);
    expect(inPanel(find.text('1 failed')), findsOneWidget, reason: 'a failure is not hidden behind what still runs');
    expect(inPanel(find.byType(TransferRow)), findsNothing);
    expect(tester.getSize(find.byType(TransferPanel)).height, lessThan(50));

    await tester.tap(inPanel(find.text('1 running')));
    await tester.pump();
    expect(inPanel(find.text('a.zip')), findsOneWidget);
    expect(inPanel(find.text('b.txt')), findsOneWidget);
    expect(inPanel(find.text('c.txt')), findsNothing, reason: 'done: on the transfers page');
    expectNoOverflow(tester);
    await finish(tester, env);
  });

  testWidgets('results are counted by outcome, and the line leads to the transfers page', (tester) async {
    final (env, _) = await open(tester, [
      fakeTransfer('a.txt', TransferStatus.completed),
      fakeTransfer('c.txt', TransferStatus.cancelled),
    ]);
    // Three failures would not be "3 finished".
    await tester.tap(inPanel(find.text('1 completed, 1 cancelled')));
    await settle(tester);
    expect(GoRouter.of(rootNavigatorKey.currentContext!).state.uri.path, '/transfers');
    await finish(tester, env);
  });

  testWidgets('failed ones can be tried again together, but not without a way to their server', (tester) async {
    final gone = fakeTransfer('gone.txt', TransferStatus.failed, canReconnect: false);
    final (env, q) = await open(tester, [fakeTransfer('b.txt', TransferStatus.failed), gone]);
    await tester.tap(inPanel(find.text('2 failed')));
    await tester.pump();
    final retry = find.byWidgetPredicate((w) => w is IconAction && w.tooltip == 'Retry');
    expect(find.descendant(of: find.byType(TransferPanel), matching: retry), findsOneWidget);
    await tester.tap(inPanel(find.text('Retry failed')));
    await tester.pump();
    expect(q.calls, ['retry b.txt']);
    q.items.removeWhere((t) => t != gone);
    q.report();
    await tester.pump();
    expect(inPanel(find.text('Retry failed')), findsNothing);
    await finish(tester, env);
  });

  testWidgets('fits a phone, where it says first that someone is needed', (tester) async {
    final (env, _) = await open(tester, size: const Size(360, 740), [
      fakeTransfer(
        'a.zip',
        TransferStatus.running,
        megabytes: 100,
        doneMegabytes: 50,
        rate: 10,
        phase: TransferPhase.transferring,
      ),
      fakeTransfer('b', TransferStatus.interrupted, phase: TransferPhase.needsAttention),
    ]);
    expect(inPanel(find.text('1 needs you')), findsOneWidget);
    await tester.tap(inPanel(find.text('1 needs you')));
    await tester.pump();
    expectNoOverflow(tester);
    await finish(tester, env);
  });
}
