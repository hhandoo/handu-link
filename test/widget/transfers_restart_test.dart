// What the app itself does for transfers when it starts and when it ends.
import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/data/repositories/drift_transfer_repository.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/settings/app_lock.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';

import '../support/app_harness.dart';
import '../support/test_env.dart';

const _passphrase = 'correct horse';

/// A download the last session was in the middle of. Its server is not
/// saved, so going on ends at once with saying so, without a network.
Future<void> _leaveOne(TestEnv env) => DriftTransferRepository(env.db).insert(
  TransferRecord(
    id: 't',
    direction: TransferDirection.download,
    isDirectory: false,
    localPath: '/home/me/big.iso',
    remotePath: '/srv/big.iso',
    status: TransferStatus.running,
    server: const TransferServer(label: 'quick', host: 'quick.example.com', port: 22, username: 'deploy'),
    position: 1,
    totalBytes: 10 << 20,
    transferredBytes: 7 << 20,
    planned: true,
    createdAt: at,
    updatedAt: at,
  ),
);

void main() {
  void testApp(String name, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(name, body, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  ProviderContainer container() => ProviderScope.containerOf(rootNavigatorKey.currentContext!);

  Future<TransferTask> restored(WidgetTester tester) async {
    for (var i = 0; i < 20 && container().read(transferQueueProvider).tasks.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await settle(tester);
    }
    return container().read(transferQueueProvider).tasks.single;
  }

  testApp('transfers of the last session are back, and wait for the user', (tester) async {
    final env = await pumpApp(tester, before: _leaveOne, location: '/transfers');
    final task = await restored(tester);
    await settle(tester);
    expect((task.status, task.failure!.kind), (TransferStatus.interrupted, TransferFailureKind.appClosed));
    expect(find.text('The app was closed at 7.0 MB of 10.0 MB.'), findsOneWidget);
    await finish(tester, env);
  });

  testApp('continuing them at the start waits until the app is unlocked', (tester) async {
    final env = await pumpApp(
      tester,
      settings: const AppSettings(appLockEnabled: true, transferResumeAtStart: true),
      before: (env) async {
        await _leaveOne(env);
        await AppLockVault(env.secrets).setPassphrase(_passphrase);
      },
    );
    final task = await restored(tester);
    await settle(tester);
    expect(task.failure!.kind, TransferFailureKind.appClosed, reason: 'nothing is tried while locked');
    await tester.runAsync(() => container().read(appLockProvider.notifier).unlock(_passphrase));
    await settle(tester);
    expect(task.failure!.kind, TransferFailureKind.notSaved);
    await finish(tester, env);
  });

  testApp('closing the app stores where the transfers are', (tester) async {
    final env = await pumpApp(tester, before: _leaveOne);
    final task = await restored(tester);
    task
      ..status = TransferStatus.queued
      ..transferredBytes = 8 << 20;
    AppExitResponse? answer;
    unawaited(tester.binding.handleRequestAppExit().then((r) => answer = r));
    for (var i = 0; i < 50 && answer == null; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(answer, AppExitResponse.exit);
    final stored = await tester.runAsync(() => DriftTransferRepository(env.db).getAll());
    expect(
      (stored!.single.status, stored.single.failureKind, stored.single.transferredBytes),
      (TransferStatus.interrupted, TransferFailureKind.appClosed, 8 << 20),
    );
    await finish(tester, env);
  });
}
