import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/data/repositories/drift_transfer_repository.dart';
import 'package:handu_link/features/sftp/transfer_connections.dart';
import 'package:handu_link/features/sftp/transfer_overview.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/ssh/connection_manager.dart';
import 'package:handu_link/features/ssh/ssh_connection.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';

import '../support/fake_terminal.dart';
import '../support/test_env.dart';

/// A server that never answers, so that what is started stays started.
class _Silent extends FakeConnection {
  _Silent(super.target);
  @override
  String? get hostKeyFingerprint => 'SHA256:one-image';
  @override
  Future<SftpClient> transferSftp() => Completer<SftpClient>().future;
}

class _Manager extends Fake implements ConnectionManager {
  _Manager(this.active);
  @override
  final List<SshConnection> active;
}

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

  test('ten thousand files picked at once are added at once, each once', () async {
    final queue = TransferQueue();
    addTearDown(queue.dispose);
    var told = 0;
    queue.addListener(() => told++);
    final connection = _Silent(const SshTarget(label: 'web', host: 'web.example', username: 'me'));
    TransferTask add(int i) => queue.enqueue(
      direction: TransferDirection.download,
      localPath: '/home/me/$i',
      remotePath: '/srv/$i',
      isDirectory: false,
      connection: connection,
    );
    final time = Stopwatch()..start();
    final tasks = [for (var i = 0; i < 10000; i++) add(i)];
    // Each used to look through all before it: over 20 seconds.
    expect(time.elapsed, lessThan(const Duration(seconds: 8)));
    expect(add(9999), same(tasks.last), reason: 'it is there already');
    expect(queue.tasks, hasLength(10000));
    await pumpEventQueue();
    expect(told, lessThan(20), reason: 'the list is drawn for all of them together');
    expect(queue.tasks.where((t) => t.status == TransferStatus.running).length, const TransferSettings().maxConcurrent);
    expect([for (final t in tasks) t.position], [for (var i = 1; i <= 10000; i++) i]);
  });

  test('behind a jump host, the same address and key are not the same server', () {
    SshTarget at(String id, {bool jump = false}) => SshTarget(
      profileId: id,
      label: id,
      host: '10.0.0.5',
      username: 'root',
      jumpChain: [if (jump) const SshTarget(label: 'gate', host: 'gate.example', username: 'me')],
    );
    SshConnection? found(SshTarget began, SshTarget open) => ManagedTransferConnections(
      manager: _Manager([_Silent(open)]),
      interaction: () => throw UnimplementedError(),
      resolve: (_) async => null,
      executionPolicy: (_) async => null,
    ).live(TransferTask.serverOf(_Silent(began)));
    final office = at('office', jump: true);
    expect(found(office, at('home', jump: true)), isNull);
    expect(found(office, office), isNotNull);
    expect(found(at('one'), at('other')), isNotNull, reason: 'one address and key, reached directly');
  });

  test('a large folder is stored whole, also while its list changes', () async {
    await store('t', TransferStatus.running);
    final files = [for (var i = 0; i < 2500; i++) TransferFile(seq: i, path: 'f$i')];
    final storing = repository.addFiles('t', files);
    files.clear();
    await storing;
    expect([for (final f in await repository.files('t')) f.path], [for (var i = 0; i < 2500; i++) 'f$i']);
  });
}
