@Tags(['integration'])
@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/terminal/background_sessions.dart';
import 'package:path/path.dart' as p;

import '../support/test_sshd.dart';
import '../support/transfer_harness.dart';

const _mb = 1 << 20;

/// Notes every phase, which listeners only see ten times a second.
class _PhaseQueue extends TransferQueue {
  final phases = <TransferPhase>[];

  @override
  void setPhase(TransferTask task, TransferPhase phase) {
    super.setPhase(task, phase);
    if (phases.lastOrNull != task.phase) phases.add(task.phase);
  }
}

/// Rarer turns in the lives of transfers, against a real OpenSSH server.
void main() {
  if (!TestSshd.available) {
    test('transfer edges', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }

  late TestSshd sshd;
  late TransferLab lab;

  setUpAll(() async => sshd = await TestSshd.start());
  tearDownAll(() async => sshd.dispose());
  setUp(() async => lab = await TransferLab.start(sshd));
  tearDown(() => lab.dispose());

  test('a server that allows one session for each connection still transfers while it is browsed', () async {
    final own = await TestSshd.start(extraConfig: ['MaxSessions 1']);
    addTearDown(own.dispose);
    final it = await TransferLab.start(own);
    addTearDown(it.dispose);
    final hash = writeRandom(it.r('a.bin'), 3 * _mb);
    final conn = await it.app.connect();
    await (await conn.sftp()).listdir(it.r(''));
    await expectCompleted(it.download('a.bin', conn));
    expect(sha(it.l('a.bin')), hash);
  });

  test('a folder found while listing again is not forgotten when that stops as well', () async {
    for (final n in ['top', 'x/one', 'x/y/two']) {
      File(lab.r('tree/$n'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(n);
    }
    // Listing goes no deeper than x: it stops there each time.
    final queue = TransferQueue(maxDepth: 1);
    addTearDown(queue.dispose);
    final conn = await lab.app.connect()
      ..retain();
    final task = queue.enqueue(
      direction: TransferDirection.download,
      localPath: lab.l('tree'),
      remotePath: lab.r('tree'),
      isDirectory: true,
      connection: conn,
    );
    await queue.pause(task);
    // As after a folder x that could not be read the first time.
    task
      ..planned = true
      ..files = [
        TransferFile(seq: 0, path: '', isDirectory: true, status: TransferFileStatus.done),
        TransferFile(seq: 1, path: 'x', isDirectory: true, status: TransferFileStatus.active),
      ];
    Directory(lab.l('tree')).createSync();
    queue.resume(task);
    await waitFor(() => task.isFinished);
    expect(task.error, contains('nested'));
    queue.retry(task);
    await waitFor(() => task.isFinished);
    expect(task.status, TransferStatus.failed, reason: 'what is in x/y is missing');
    expect(task.error, contains('nested'));
  });

  test('the speed of a folder of small files is not measured anew for each of them', () async {
    for (var i = 0; i < 30; i++) {
      writeRandom(lab.r('tree/f$i'), 20000);
    }
    final queue = _PhaseQueue();
    addTearDown(queue.dispose);
    final task = queue.enqueue(
      direction: TransferDirection.download,
      localPath: lab.l('tree'),
      remotePath: lab.r('tree'),
      isDirectory: true,
      connection: await lab.app.connect(),
    );
    await expectCompleted(task);
    expect(queue.phases.where((x) => x == TransferPhase.transferring), hasLength(1));
    expect(queue.phases.where((x) => x == TransferPhase.finishing), hasLength(1));
  });

  test('transferFile never takes an earlier copy of the same file for its own', () async {
    final conn = await lab.app.connect()
      ..retain();
    writeRandom(lab.r('a.bin'), 20 * _mb);
    Future<TransferOutcome> get() => lab.queue.transferFile(
      direction: TransferDirection.download,
      source: lab.r('a.bin'),
      target: lab.l('a.bin'),
      connection: conn,
    );
    final first = get();
    await waitFor(() => lab.queue.tasks.single.transferredBytes > 0);
    final outcomes = await Future.wait([first, get()]);
    expect(outcomes.map((o) => o.isCompleted), [true, true]);
    expect(identical(outcomes[0].task, outcomes[1].task), isFalse);
    await conn.release();
  });

  test('"Disconnect" on the phone also ends the attempts to connect again', () async {
    writeRandom(lab.r('a.bin'), 20 * _mb);
    final task = lab.download('a.bin', await lab.app.connect());
    final cut = lab.relay.cutAfter(downBytes: 4 * _mb, thenRefuse: true);
    await cut;
    await waitFor(() => task.isRecovering);
    lab.app.container.read(backgroundSessionsProvider).disconnectAll();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final before = lab.relay.accepted;
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(lab.relay.accepted, before);
    expect((task.isRecovering, task.failure?.kind), (false, TransferFailureKind.disconnected));
    lab.relay.refuse = false;
    lab.queue.resume(task);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), sha(lab.r('a.bin')));
  });

  test('a transfer paused while it reconnects can be resumed at once', () async {
    writeRandom(lab.r('a.bin'), 20 * _mb);
    final task = lab.download('a.bin', await lab.app.connect());
    final cut = lab.relay.cutAfter(downBytes: 4 * _mb);
    await cut;
    await waitFor(() => task.phase == TransferPhase.reconnecting);
    unawaited(lab.queue.pause(task));
    lab.queue.resume(task);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), sha(lab.r('a.bin')));
  });

  test('a cancelled transfer can be retried while its partial file is still being removed', () async {
    writeRandom(lab.l('a.bin'), 20 * _mb);
    final conn = await lab.app.connect()
      ..retain();
    for (var i = 0; i < 4; i++) {
      final task = lab.upload('a.bin', conn);
      await waitFor(() => task.transferredBytes > _mb);
      final cancelled = lab.queue.cancel(task);
      expect(lab.queue.retry(task), isNotNull);
      await cancelled;
      await expectCompleted(task);
      expect(sha(lab.r('a.bin')), sha(lab.l('a.bin')));
    }
    await conn.release();
  });

  test('after a power cut, blocks that never reached the disk are copied again', () async {
    final hash = writeRandom(lab.r('a.bin'), 24 * _mb);
    final task = lab.download('a.bin', await lab.app.connect());
    await waitFor(() => task.transferredBytes > 8 * _mb);
    await lab.queue.pause(task);
    final partial = lab.localPartials.single;
    // The file system kept the length, and the end, but not what is between.
    final raf = partial.openSync(mode: FileMode.append)
      ..setPositionSync(5 * _mb)
      ..writeFromSync(Uint8List(64 * 1024));
    raf.closeSync();
    task.files.single.synced = 0;
    lab.queue.resume(task);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);
  });

  test('"continue" for a file that appeared meanwhile leaves no partial file behind', () async {
    writeRandom(lab.r('a.bin'), 12 * _mb);
    final whole = File(lab.r('a.bin')).readAsBytesSync();
    final task = lab.download('a.bin', await lab.app.connect());
    await waitFor(() => task.transferredBytes > 0);
    File(lab.l('a.bin')).writeAsBytesSync(whole.sublist(0, _mb));
    await waitFor(() => task.phase == TransferPhase.needsDecision);
    lab.queue.resolveConflicts(task, TransferConflictPolicy.resume);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), sha(lab.r('a.bin')));
    expect(lab.localPartials, isEmpty);
  });

  test('restarting a finished transfer copies it again, also when only older files are replaced', () async {
    writeRandom(lab.r('a.bin'), 100000);
    final conn = await lab.app.connect()
      ..retain();
    final task = lab.download('a.bin', conn, options: const TransferOptions(conflict: TransferConflictPolicy.newer));
    await expectCompleted(task);
    File(lab.l('a.bin')).writeAsStringSync('spoiled');
    await lab.queue.restart(task);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), sha(lab.r('a.bin')));
    expect(task.skippedCount, 0);
    await conn.release();
  });

  test('a copy that got another name is found under it', () async {
    File(lab.r('a.txt')).writeAsStringSync('new');
    File(lab.l('a.txt')).writeAsStringSync('old');
    final outcome = await lab.queue.transferFile(
      direction: TransferDirection.download,
      source: lab.r('a.txt'),
      target: lab.l('a.txt'),
      connection: await lab.app.connect(),
      conflict: TransferConflictPolicy.rename,
    );
    expect(outcome.destination, lab.l('a (1).txt'));
    expect(File(outcome.destination).readAsStringSync(), 'new');
  });

  test('a saved connection that leads elsewhere now needs one confirmation, not one after every drop', () async {
    final hash = writeRandom(lab.r('a.bin'), 30 * _mb);
    final task = lab.download('a.bin', await lab.app.connect());
    final cut = lab.relay.cutAfter(downBytes: 6 * _mb, thenRefuse: true);
    await cut;
    final repo = lab.app.container.read(connectionRepositoryProvider);
    await repo.upsert((await repo.getAll()).single.copyWith(host: 'localhost'));
    lab.relay.refuse = false;
    await waitFor(() => task.phase == TransferPhase.needsAttention);
    expect(task.failure!.kind, TransferFailureKind.serverChanged);
    final again = lab.relay.cutAfter(downBytes: 8 * _mb);
    lab.queue.resume(task);
    await again;
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);
  });

  test('the old file is back under its name when an upload cut between two renames cannot go on', () async {
    final plain = await TestSshd.start(
      extraConfig: ['Match all', 'ForceCommand /usr/lib/openssh/sftp-server -P posix-rename'],
    );
    addTearDown(plain.dispose);
    final it = await TransferLab.start(plain);
    addTearDown(it.dispose);
    writeRandom(it.l('a.bin'), 10 * _mb);
    File(it.r('a.bin')).writeAsStringSync('old');
    final conn = await it.app.connect()
      ..retain();
    final task = it.upload('a.bin', conn);
    await waitFor(() => task.transferredBytes > _mb);
    await it.queue.pause(task);
    // As the first rename leaves it.
    final partial = it.remotePartials.single;
    File(it.r('a.bin')).renameSync(partial.path.replaceFirst('handulink-part', 'handulink-old'));
    task.files.single.status = TransferFileStatus.finishing;
    File(it.l('a.bin')).writeAsStringSync('edited meanwhile');
    it.queue.resume(task);
    await waitFor(() => task.isFinished);
    expect(task.failure!.kind, TransferFailureKind.sourceChanged);
    expect(File(it.r('a.bin')).readAsStringSync(), 'old');
    await conn.release();
  }, skip: File('/usr/lib/openssh/sftp-server').existsSync() ? null : 'sftp-server is elsewhere');

  test('a folder that takes no new files gets its file written in place, and says so', () async {
    Directory(lab.r('fixed')).createSync();
    File(lab.r('fixed/a.bin')).writeAsStringSync('old');
    Directory(lab.l('fixed')).createSync();
    final hash = writeRandom(lab.l('fixed/a.bin'), 3 * _mb);
    if (Process.runSync('chattr', ['+i', lab.r('fixed')]).exitCode != 0) {
      return markTestSkipped('chattr does not work here');
    }
    addTearDown(() => Process.runSync('chattr', ['-i', lab.r('fixed')]));
    final task = lab.upload(p.join('fixed', 'a.bin'), await lab.app.connect());
    await expectCompleted(task);
    expect(sha(lab.r('fixed/a.bin')), hash);
    expect(task.note, startsWith('Written straight into the file'));
  });
}
