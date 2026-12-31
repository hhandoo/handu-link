import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/data/repositories/drift_transfer_repository.dart';
import 'package:handu_link/features/sftp/transfer_overview.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';

import '../support/test_env.dart';

/// What the queue keeps of transfers that are not running, without a server.
void main() {
  late TestEnv env;
  late DriftTransferRepository repository;
  setUp(() {
    env = TestEnv();
    repository = DriftTransferRepository(env.db);
  });
  tearDown(() => env.dispose());

  final at = DateTime(2026, 1, 2);

  Future<void> store(String id, TransferStatus status, {TransferFailureKind? failure, String? why, int arrived = 0}) =>
      repository.insert(
        TransferRecord(
          id: id,
          direction: TransferDirection.upload,
          isDirectory: false,
          localPath: '/home/me/$id',
          remotePath: '/srv/$id',
          status: status,
          server: const TransferServer(label: 'web', host: 'web.example', port: 22, username: 'me'),
          position: 1,
          totalBytes: 10 << 20,
          transferredBytes: arrived,
          failureKind: failure,
          failureMessage: why,
          createdAt: at,
          updatedAt: at,
        ),
      );

  Future<TransferQueue> restored({int historyLimit = 200}) async {
    final queue = TransferQueue(repository: repository, historyLimit: historyLimit);
    addTearDown(queue.dispose);
    await queue.restore();
    return queue;
  }

  test('"Pause all" keeps the reason of what was interrupted, also after a restart', () async {
    const why = 'Signing in to web needs your password.';
    await store('t', TransferStatus.interrupted, failure: TransferFailureKind.signInNeeded, why: why, arrived: 1 << 20);
    final queue = await restored();
    await queue.pauseAll();
    final task = queue.tasks.single;
    expect(task.status, TransferStatus.paused);
    expect(task.statusText(), 'Paused at 1.0 MB of 10.0 MB. $why');
    final again = (await restored()).tasks.single;
    expect((again.status, again.error), (TransferStatus.paused, why));
  });

  test('resuming after "Pause all" agrees to no other server', () async {
    await store('t', TransferStatus.interrupted, failure: TransferFailureKind.serverChanged, why: 'It moved.');
    final queue = await restored();
    final task = queue.tasks.single;
    await queue.pauseAll();
    queue.resume(task);
    expect(task.serverAccepted, isFalse, reason: 'the question was not on show');
  });

  test('old failures with a partial copy outlive the limit of the history', () async {
    await store('kept', TransferStatus.failed, failure: TransferFailureKind.server, why: 'x', arrived: 5 << 20);
    await store('gone', TransferStatus.failed, failure: TransferFailureKind.server, why: 'x');
    await store('last', TransferStatus.paused);
    final queue = await restored(historyLimit: 1);
    await queue.cancel(queue.tasks.firstWhere((t) => t.id == 'last'));
    expect(queue.tasks.map((t) => t.id), contains('kept'), reason: 'Retry can still go on from its partial copy');
    expect(queue.tasks.map((t) => t.id), isNot(contains('gone')));
  });
}
