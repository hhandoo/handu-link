@Tags(['integration'])
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';
import 'package:path/path.dart' as p;

import '../support/test_env.dart';
import '../support/test_sshd.dart';
import '../support/transfer_harness.dart';

const _mb = 1 << 20;

/// Whole lives of transfers against a real OpenSSH server behind a relay
/// that can be cut. Hashes prove that nothing is missing, doubled or
/// damaged; the relay's counters prove that only the rest was copied.
void main() {
  if (!TestSshd.available) {
    test('transfer lifecycle', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }

  late TestSshd sshd;
  late TransferLab lab;

  setUpAll(() async => sshd = await TestSshd.start());
  tearDownAll(() async => sshd.dispose());
  setUp(() async => lab = await TransferLab.start(sshd));
  tearDown(() => lab.dispose());

  /// What may cross besides the rest of a file: signing in, the compared
  /// tail, requests and packet framing.
  void expectOnlyRest(int crossed, int rest) {
    expect(crossed, greaterThanOrEqualTo(rest), reason: 'the rest has to come');
    expect(crossed, lessThan(rest * 1.02 + 256 * 1024), reason: 'and nothing that had arrived before');
  }

  test('1. a download arrives whole, with its time, and leaves nothing behind', () async {
    final hash = writeRandom(lab.r('a.bin'), 5 * _mb + 123);
    File(lab.r('a.bin')).setLastModifiedSync(DateTime(2020, 2, 3, 4, 5, 6));
    final task = lab.download('a.bin', await lab.app.connect());
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);
    expect(File(lab.l('a.bin')).lastModifiedSync(), DateTime(2020, 2, 3, 4, 5, 6));
    expect(lab.localPartials, isEmpty);
    expect((task.progress, task.transferredBytes), (1, 5 * _mb + 123));
    expect(task.verification, TransferVerification.size, reason: 'never more than was checked');
  });

  test('2. an upload arrives whole, and the file it replaces is whole until then', () async {
    final hash = writeRandom(lab.l('a.bin'), 5 * _mb + 77);
    File(lab.l('a.bin')).setLastModifiedSync(DateTime(2021, 2, 3, 4, 5, 6));
    File(lab.r('a.bin')).writeAsStringSync('old');
    chmod(lab.r('a.bin'), '640');
    final task = lab.upload('a.bin', await lab.app.connect());
    await waitFor(() => task.transferredBytes > 0);
    if (!task.isFinished) expect(File(lab.r('a.bin')).readAsStringSync(), 'old');
    await expectCompleted(task);
    expect(sha(lab.r('a.bin')), hash);
    expect(File(lab.r('a.bin')).lastModifiedSync(), DateTime(2021, 2, 3, 4, 5, 6));
    expect(modeOf(lab.r('a.bin')), int.parse('640', radix: 8), reason: 'it keeps its permissions');
    expect(lab.remotePartials, isEmpty);
  });

  test('3. a drop interrupts a download, says so at once and keeps what has arrived', () async {
    lab.settings = lab.settings.copyWith(transferAutoReconnect: false);
    await lab.app.quit();
    lab.launch();
    writeRandom(lab.r('a.bin'), 20 * _mb);
    final conn = await lab.app.connect();
    final cut = lab.relay.cutAfter(downBytes: 12 * _mb);
    final events = <TransferEventKind>[];
    lab.queue.events.listen((e) => events.add(e.kind));
    final task = lab.download('a.bin', conn);
    await cut;
    await waitFor(() => task.status == TransferStatus.interrupted);
    expect((task.phase, task.failure!.kind), (TransferPhase.connectionLost, TransferFailureKind.connectionLost));
    expect((task.isActive, task.bytesPerSecond, task.remaining), (false, 0, null));
    expect(events, [TransferEventKind.connectionLost]);
    final partial = lab.localPartials.single;
    expect(partial.lengthSync(), task.transferredBytes);
    expect(task.transferredBytes, greaterThan(10 * _mb));
    expect(modeOf(partial.path), int.parse('600', radix: 8));
    expect(File(lab.l('a.bin')).existsSync(), isFalse, reason: 'nothing under the real name');
  });

  test('4. a dropped download goes on by itself from where it stopped', () async {
    final hash = writeRandom(lab.r('a.bin'), 30 * _mb);
    final conn = await lab.app.connect();
    final cut = lab.relay.cutAfter(downBytes: 21 * _mb);
    final events = <TransferEventKind>[];
    lab.queue.events.listen((e) => events.add(e.kind));
    final phases = <TransferPhase>[];
    final task = lab.download('a.bin', conn);
    lab.queue.addListener(() {
      if (phases.lastOrNull != task.phase) phases.add(task.phase);
    });
    await cut;
    await waitFor(() => task.status == TransferStatus.interrupted);
    final had = lab.localPartials.single.lengthSync();
    lab.relay.reset();
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);
    expect(had, greaterThan(18 * _mb));
    expectOnlyRest(lab.relay.down, 30 * _mb - had);
    expect(
      phases,
      containsAllInOrder([
        TransferPhase.waitingToReconnect,
        TransferPhase.reconnecting,
        TransferPhase.authenticating,
        TransferPhase.restoringSftp,
        TransferPhase.transferring,
      ]),
    );
    expect(events, [
      TransferEventKind.connectionLost,
      TransferEventKind.connectionRestored,
      TransferEventKind.resumed,
      TransferEventKind.completed,
    ]);
    expect(task.resumed, isTrue);
    expect(lab.localPartials, isEmpty);
    expect(lab.app.interaction.hostKeyRequests, hasLength(1), reason: 'asked the first time only');
  });

  test('4. a dropped upload goes on by itself, whatever the drop left in its partial file', () async {
    final hash = writeRandom(lab.l('a.bin'), 30 * _mb);
    File(lab.r('a.bin')).writeAsStringSync('old');
    final conn = await lab.app.connect();
    final cut = lab.relay.cutAfter(upBytes: 20 * _mb);
    final task = lab.upload('a.bin', conn);
    await cut;
    await waitFor(() => task.status == TransferStatus.interrupted);
    expect(File(lab.r('a.bin')).readAsStringSync(), 'old');
    // As when only later writes made it: a hole at the end.
    final partial = lab.remotePartials.single;
    final confirmed = task.transferredBytes;
    final raf = partial.openSync(mode: FileMode.append);
    raf
      ..setPositionSync(confirmed + 100000)
      ..writeFromSync(randomBytes(50000))
      ..closeSync();
    lab.relay.reset();
    await expectCompleted(task);
    expect(sha(lab.r('a.bin')), hash);
    expect(confirmed, greaterThan(15 * _mb));
    expectOnlyRest(lab.relay.up, 30 * _mb - confirmed);
    expect(lab.remotePartials, isEmpty);
  });

  test('5. several drops, one of them while reconnecting, cost no more than what is missing', () async {
    final hash = writeRandom(lab.r('a.bin'), 24 * _mb);
    final conn = await lab.app.connect();
    final task = lab.download('a.bin', conn);
    var total = 0;
    for (var i = 0; i < 3; i++) {
      await lab.relay.cutAfter(downBytes: 6 * _mb);
      await waitFor(() => task.status == TransferStatus.interrupted);
      total += lab.relay.down;
      lab.relay.reset();
    }
    // And one in the middle of signing in.
    await lab.relay.cutAfter(downBytes: 1000);
    await expectCompleted(task);
    total += lab.relay.down;
    expect(sha(lab.l('a.bin')), hash);
    // What was on its way at each cut is lost.
    expect(total, lessThan(24 * _mb + 8 * _mb));
    expect(task.failure, isNull);
  });

  for (final crash in [true, false]) {
    test('6. a download ${crash ? 'cut short by a crash' : 'stopped by quitting'} goes on after a restart', () async {
      final hash = writeRandom(lab.r('a.bin'), 30 * _mb);
      final conn = await lab.app.connect();
      final cut = lab.relay.cutAfter(downBytes: 18 * _mb, thenRefuse: true);
      final first = lab.download('a.bin', conn);
      await cut;
      crash ? await lab.app.crash() : await lab.app.quit();
      final had = lab.localPartials.single.lengthSync();
      expect(had, greaterThan(10 * _mb));

      lab.launch();
      await lab.queue.restore();
      final task = lab.queue.tasks.single;
      expect((task.id, task.status), (first.id, TransferStatus.interrupted));
      expect(task.failure!.kind, TransferFailureKind.appClosed);
      expect((task.name, task.totalBytes, task.server.label), ('a.bin', 30 * _mb, 'lab'));
      if (!crash) expect(task.transferredBytes, had);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(task.status, TransferStatus.interrupted, reason: 'the setting says not to start by itself');

      lab.relay
        ..refuse = false
        ..reset();
      lab.queue.resume(task);
      await expectCompleted(task);
      expect(sha(lab.l('a.bin')), hash);
      expectOnlyRest(lab.relay.down, 30 * _mb - had);
    });
  }

  test('6. an upload goes on after a crash', () async {
    final hash = writeRandom(lab.l('a.bin'), 24 * _mb);
    final cut = lab.relay.cutAfter(upBytes: 16 * _mb, thenRefuse: true);
    lab.upload('a.bin', await lab.app.connect());
    await cut;
    await lab.app.crash();
    final had = lab.remotePartials.single.lengthSync();
    lab.launch();
    await lab.queue.restore();
    lab.relay
      ..refuse = false
      ..reset();
    final task = lab.queue.tasks.single;
    lab.queue.resume(task);
    await expectCompleted(task);
    expect(sha(lab.r('a.bin')), hash);
    // Goes back by no more than what may have been on its way.
    expect(lab.relay.up, lessThan((24 * _mb - had + 2 * _mb) * 1.02 + 256 * 1024));
  });

  test('7. a file that changed on the server meanwhile is never continued', () async {
    writeRandom(lab.r('a.bin'), 20 * _mb);
    final conn = await lab.app.connect();
    final cut = lab.relay.cutAfter(downBytes: 12 * _mb, thenRefuse: true);
    final task = lab.download('a.bin', conn);
    await cut;
    await waitFor(() => task.status == TransferStatus.interrupted);
    // Same size, other content and time.
    final hash = writeRandom(lab.r('a.bin'), 20 * _mb);
    File(lab.r('a.bin')).setLastModifiedSync(DateTime.now().add(const Duration(hours: 1)));
    lab.relay.refuse = false;
    await waitFor(() => task.isFinished);
    expect((task.status, task.failure!.kind), (TransferStatus.failed, TransferFailureKind.sourceChanged));
    expect(task.error, contains('changed on the server'));
    expect(File(lab.l('a.bin')).existsSync(), isFalse);
    expect(lab.localPartials.single.lengthSync(), greaterThan(8 * _mb), reason: 'the old part is kept until told');
    expect(lab.queue.canRetry(task), isTrue);
    lab.queue.retry(task);
    await waitFor(() => task.isActive);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash, reason: 'the new version, all of it');
    expect(lab.localPartials, isEmpty);
  });

  test('7. a change that size and time do not show is found by the last bytes', () async {
    writeRandom(lab.r('a.bin'), 20 * _mb);
    final time = File(lab.r('a.bin')).lastModifiedSync();
    final conn = await lab.app.connect();
    final cut = lab.relay.cutAfter(downBytes: 12 * _mb, thenRefuse: true);
    final task = lab.download('a.bin', conn);
    await cut;
    await waitFor(() => task.status == TransferStatus.interrupted);
    final hash = writeRandom(lab.r('a.bin'), 20 * _mb);
    File(lab.r('a.bin')).setLastModifiedSync(time);
    lab.relay.refuse = false;
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);
    expect(task.note, contains('did not match'));
  });

  test('8. a file deleted on the server meanwhile fails, and its partial can still be used', () async {
    final hash = writeRandom(lab.r('a.bin'), 20 * _mb);
    final conn = await lab.app.connect();
    final cut = lab.relay.cutAfter(downBytes: 12 * _mb, thenRefuse: true);
    final task = lab.download('a.bin', conn);
    await cut;
    await waitFor(() => task.status == TransferStatus.interrupted);
    File(lab.r('a.bin')).renameSync(lab.r('b.bin'));
    lab.relay.refuse = false;
    await waitFor(() => task.isFinished);
    expect((task.status, task.failure!.kind), (TransferStatus.failed, TransferFailureKind.notFound));
    final had = lab.localPartials.single.lengthSync();
    File(lab.r('b.bin')).renameSync(lab.r('a.bin'));
    lab.relay.reset();
    lab.queue.retry(task);
    await waitFor(() => task.isActive);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);
    expectOnlyRest(lab.relay.down, 20 * _mb - had);
  });

  group('9. conflicts', () {
    Future<TransferTask> one(TransferConflictPolicy policy, {bool up = false}) async {
      final conn = await lab.app.connect();
      final options = TransferOptions(conflict: policy);
      final task = up ? lab.upload('a.bin', conn, options: options) : lab.download('a.bin', conn, options: options);
      await waitFor(() => task.isFinished || task.isStopped);
      return task;
    }

    for (final up in [false, true]) {
      final way = up ? 'upload' : 'download';
      String from(String n) => up ? lab.l(n) : lab.r(n);
      String to(String n) => up ? lab.r(n) : lab.l(n);

      test('$way: skip leaves the file, keep both adds a number, newer replaces only an older one', () async {
        File(from('a.bin')).writeAsStringSync('new');
        File(to('a.bin')).writeAsStringSync('old');
        File(to('a.bin')).setLastModifiedSync(DateTime.now().add(const Duration(hours: 1)));
        var task = await one(TransferConflictPolicy.skip, up: up);
        expect((task.status, task.skippedNote), (TransferStatus.completed, 'skipped 1 item'));
        expect(File(to('a.bin')).readAsStringSync(), 'old');
        task = await one(TransferConflictPolicy.newer, up: up);
        expect((task.status, task.skippedCount), (TransferStatus.completed, 1));
        expect(File(to('a.bin')).readAsStringSync(), 'old');
        task = await one(TransferConflictPolicy.rename, up: up);
        expect((task.status, task.skippedCount), (TransferStatus.completed, 0));
        expect(File(to('a.bin')).readAsStringSync(), 'old');
        expect(File(to('a (1).bin')).readAsStringSync(), 'new');
        File(to('a.bin')).setLastModifiedSync(DateTime(2000));
        task = await one(TransferConflictPolicy.newer, up: up);
        expect(File(to('a.bin')).readAsStringSync(), 'new');
      });

      test('$way: ask waits for the decision, then does it', () async {
        File(from('a.bin')).writeAsStringSync('new');
        File(to('a.bin')).writeAsStringSync('old');
        final task = await one(TransferConflictPolicy.ask, up: up);
        expect((task.status, task.phase), (TransferStatus.paused, TransferPhase.needsDecision));
        expect(task.failure!.kind, TransferFailureKind.exists);
        lab.queue.resume(task);
        expect(task.status, TransferStatus.paused, reason: 'resuming decides nothing');
        lab.queue.resolveConflicts(task, TransferConflictPolicy.overwrite);
        await expectCompleted(task);
        expect(File(to('a.bin')).readAsStringSync(), 'new');
      });

      test('$way: continue completes the beginning that is there, and cancelling gives it back', () async {
        final hash = writeRandom(from('a.bin'), 12 * _mb);
        final whole = File(from('a.bin')).readAsBytesSync();
        File(to('a.bin')).writeAsBytesSync(whole.sublist(0, 8 * _mb));
        lab.relay.reset();
        final task = await one(TransferConflictPolicy.resume, up: up);
        expect(task.status, TransferStatus.completed, reason: task.error);
        expect(sha(to('a.bin')), hash);
        expect(up ? lab.relay.up : lab.relay.down, lessThan(5 * _mb));

        File(to('a.bin')).writeAsBytesSync(whole.sublist(0, 2 * _mb));
        final conn = await lab.app.connect();
        final again = (up ? lab.upload : lab.download)(
          'a.bin',
          conn,
          options: const TransferOptions(conflict: TransferConflictPolicy.resume),
        );
        await waitFor(() => again.transferredBytes > 3 * _mb);
        await lab.queue.cancel(again);
        expect(File(to('a.bin')).lengthSync(), 2 * _mb);

        // Not the beginning of the source: never appended to.
        final other = randomBytes(1 * _mb);
        File(to('a.bin')).writeAsBytesSync(other);
        final refused = await one(TransferConflictPolicy.resume, up: up);
        expect(refused.phase, TransferPhase.needsDecision);
        expect(File(to('a.bin')).readAsBytesSync(), other);
      });

      test('$way: a file that appears while it runs is not replaced', () async {
        writeRandom(from('a.bin'), 20 * _mb);
        final conn = await lab.app.connect();
        final task = up ? lab.upload('a.bin', conn) : lab.download('a.bin', conn);
        await waitFor(() => task.transferredBytes > 0);
        File(to('a.bin')).writeAsStringSync('someone else');
        await waitFor(() => task.isStopped || task.isFinished);
        expect(task.phase, TransferPhase.needsDecision);
        expect(File(to('a.bin')).readAsStringSync(), 'someone else');
        lab.relay.reset();
        lab.queue.resolveConflicts(task, TransferConflictPolicy.rename);
        await expectCompleted(task);
        expect(File(to('a.bin')).readAsStringSync(), 'someone else');
        expect(sha(to('a (1).bin')), sha(from('a.bin')));
        // An upload goes back by what may have been on its way.
        expect(up ? lab.relay.up : lab.relay.down, lessThan(3 * _mb), reason: 'it had all arrived');
      });
    }

    test('in a folder: what is not taken goes on, and only then the decision is asked', () async {
      for (final n in ['one', 'two', 'three']) {
        File(lab.r('tree/$n'))
          ..parent.createSync(recursive: true)
          ..writeAsStringSync('new $n');
      }
      File(lab.l('tree/two'))
        ..parent.createSync()
        ..writeAsStringSync('old');
      final task = lab.download(
        'tree',
        await lab.app.connect(),
        dir: true,
        options: const TransferOptions(conflict: TransferConflictPolicy.ask),
      );
      await waitFor(() => task.phase == TransferPhase.needsDecision);
      expect(task.conflicts.map((f) => f.path), ['two']);
      expect(File(lab.l('tree/three')).readAsStringSync(), 'new three');
      lab.queue.resolveConflicts(task, TransferConflictPolicy.skip);
      await expectCompleted(task);
      expect(File(lab.l('tree/two')).readAsStringSync(), 'old');
      expect((task.filesTotal, task.filesDone, task.skippedCount), (2, 2, 1));
    });

    for (final up in [true, false]) {
      test('in a folder: each ${up ? 'uploaded' : 'downloaded'} file is compared and decided about', () async {
        final (from, to) = up ? (lab.l, lab.r) : (lab.r, lab.l);
        for (final n in ['one', 'two', 'three']) {
          for (final (side, text) in [(from, 'new $n'), (to, 'old')]) {
            File(side('tree/$n'))
              ..parent.createSync(recursive: true)
              ..writeAsStringSync(text);
          }
        }
        File(to('tree/two')).setLastModifiedSync(DateTime(2020, 1, 2, 3, 4, 5));
        final connection = await lab.app.connect();
        const options = TransferOptions(conflict: TransferConflictPolicy.ask);
        final task = up
            ? lab.upload('tree', connection, dir: true, options: options)
            : lab.download('tree', connection, dir: true, options: options);
        await waitFor(() => task.phase == TransferPhase.needsDecision);
        final files = {for (final f in task.conflicts) f.path: f};
        expect(files.keys, unorderedEquals(['one', 'two', 'three']));
        final there = await lab.queue.destinationOf(task, files['two']!);
        expect((there!.size, there.modified), (3, DateTime(2020, 1, 2, 3, 4, 5)));

        lab.queue.decideConflicts(task, {
          files['one']!: TransferConflictPolicy.overwrite,
          files['two']!: TransferConflictPolicy.skip,
          files['three']!: TransferConflictPolicy.rename,
        });
        await expectCompleted(task);
        String read(String n) => File(to('tree/$n')).readAsStringSync();
        expect([read('one'), read('two'), read('three'), read('three (1)')], ['new one', 'old', 'old', 'new three']);
      });
    }
  });

  test('10. a download that does not fit is not begun, and goes on once there is space', () async {
    final hash = writeRandom(lab.r('a.bin'), 5 * _mb);
    var free = 1 * _mb;
    // Held as by an open SFTP page: this queue cannot connect by itself.
    final conn = await lab.app.connect()
      ..retain();
    final queue = TransferQueue(freeSpace: (_) async => free);
    addTearDown(queue.dispose);
    final task = queue.enqueue(
      direction: TransferDirection.download,
      localPath: lab.l('a.bin'),
      remotePath: lab.r('a.bin'),
      isDirectory: false,
      connection: conn,
    );
    await waitFor(() => task.isFinished);
    expect((task.status, task.failure!.kind), (TransferStatus.failed, TransferFailureKind.noSpace));
    expect(task.error, 'Not enough space on this computer: 5.0 MB needed, 1.0 MB free.');
    expect(lab.localPartials, isEmpty);
    free = 1 << 40;
    queue.retry(task);
    await waitFor(() => task.isActive);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);
  });

  test('10. a disk that fills up stops the download, keeps the part, and Retry goes on', () async {
    // A small file system of its own, in a user namespace if need be.
    final mount = Directory(lab.l('small'))..createSync();
    if (Process.runSync('mount', ['-t', 'tmpfs', '-o', 'size=6m', 'tmpfs', mount.path]).exitCode != 0) {
      markTestSkipped('may not mount a tmpfs');
      return;
    }
    try {
      final hash = writeRandom(lab.r('a.bin'), 5 * _mb);
      File(p.join(mount.path, 'filler')).writeAsBytesSync(randomBytes(3 * _mb));
      final conn = await lab.app.connect()
        ..retain();
      // Does not know how much is free, as on some systems.
      final queue = TransferQueue(freeSpace: (_) async => null);
      addTearDown(queue.dispose);
      final events = <TransferEventKind>[];
      queue.events.listen((e) => events.add(e.kind));
      final task = queue.enqueue(
        direction: TransferDirection.download,
        localPath: p.join(mount.path, 'a.bin'),
        remotePath: lab.r('a.bin'),
        isDirectory: false,
        connection: conn,
      );
      await waitFor(() => task.isFinished);
      expect((task.status, task.failure!.kind), (TransferStatus.failed, TransferFailureKind.noSpace));
      expect(events, contains(TransferEventKind.noSpace));
      final had = TransferLab.partials(mount.path).single.lengthSync();
      expect(had, greaterThan(2 * _mb));
      expect(conn.isConnected, isTrue);
      File(p.join(mount.path, 'filler')).deleteSync();
      lab.relay.reset();
      queue.retry(task);
      await waitFor(() => task.isActive);
      await expectCompleted(task);
      expect(sha(p.join(mount.path, 'a.bin')), hash);
      expectOnlyRest(lab.relay.down, 5 * _mb - had);
    } finally {
      Process.runSync('umount', [mount.path]);
    }
  });

  group('11. cancelling', () {
    test('a download removes its partial file, and keeps it when asked to', () async {
      writeRandom(lab.r('a.bin'), 40 * _mb);
      final conn = await lab.app.connect();
      File(lab.l('a.bin')).writeAsStringSync('mine');
      final task = lab.download('a.bin', conn);
      await waitFor(() => task.transferredBytes > _mb);
      await lab.queue.cancel(task, keepPartial: true);
      expect(task.status, TransferStatus.cancelled);
      expect(lab.localPartials, hasLength(1));
      expect(lab.queue.canRetry(task), isTrue);
      final had = lab.localPartials.single.lengthSync();
      lab.relay.reset();
      lab.queue.retry(task);
      await waitFor(() => task.transferredBytes > had);
      expect(lab.relay.down, lessThan(task.transferredBytes - had + 6 * _mb));
      await lab.queue.cancel(task);
      expect(lab.localPartials, isEmpty);
      expect(File(lab.l('a.bin')).readAsStringSync(), 'mine');
    });

    test('an upload never harms the file it was to replace', () async {
      writeRandom(lab.l('a.bin'), 40 * _mb);
      File(lab.r('a.bin')).writeAsStringSync('precious');
      final task = lab.upload('a.bin', await lab.app.connect());
      await waitFor(() => task.transferredBytes > _mb);
      await lab.queue.cancel(task);
      expect(File(lab.r('a.bin')).readAsStringSync(), 'precious');
      expect(lab.remotePartials, isEmpty);
    });

    test('works at once on a connection that has gone silent, and frees the slot', () async {
      writeRandom(lab.r('a.bin'), 40 * _mb);
      final task = lab.download('a.bin', await lab.app.connect());
      await waitFor(() => task.transferredBytes > _mb);
      lab.relay.frozen = true;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final watch = Stopwatch()..start();
      await lab.queue.cancel(task);
      expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
      expect(lab.localPartials, isEmpty);
      lab.relay
        ..frozen = false
        ..cut();
      File(lab.r('b.txt')).writeAsStringSync('b');
      await expectCompleted(lab.download('b.txt', await lab.app.connect()));
    });

    test('an upload without a connection removes its partial once there is one', () async {
      writeRandom(lab.l('a.bin'), 20 * _mb);
      final cut = lab.relay.cutAfter(upBytes: 8 * _mb, thenRefuse: true);
      final task = lab.upload('a.bin', await lab.app.connect());
      await cut;
      await waitFor(() => task.status == TransferStatus.interrupted);
      await lab.queue.cancel(task);
      expect(task.discardPending, isTrue);
      expect(lab.remotePartials, hasLength(1));
      lab.queue.clearFinished();
      expect(lab.queue.tasks, isEmpty);
      await lab.app.quit();
      lab.launch();
      await lab.queue.restore();
      expect(lab.queue.tasks, isEmpty);
      lab.relay.refuse = false;
      await lab.app.connect();
      await waitFor(() => lab.remotePartials.isEmpty);
    });
  });

  test('12. retry works on another connection, and restart begins from zero', () async {
    lab.settings = lab.settings.copyWith(transferAutoReconnect: false);
    await lab.app.quit();
    lab.launch();
    final hash = writeRandom(lab.r('a.bin'), 20 * _mb);
    final conn = await lab.app.connect();
    chmod(lab.r('a.bin'), '644');
    final cut = lab.relay.cutAfter(downBytes: 9 * _mb);
    final task = lab.download('a.bin', conn);
    await cut;
    await waitFor(() => task.status == TransferStatus.interrupted);
    await lab.queue.cancel(task, keepPartial: true);
    expect(conn.isConnected, isFalse);
    expect(lab.queue.canRetry(task), isTrue, reason: 'the connection is saved, so it can be opened again');
    lab.queue.retry(task);
    await waitFor(() => task.isActive);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);

    lab.relay.reset();
    await lab.queue.restart(task);
    await expectCompleted(task);
    expect(lab.relay.down, greaterThan(20 * _mb));
    expect(sha(lab.l('a.bin')), hash);
    expect(lab.queue.tasks, hasLength(1));
  });

  test('13. downloads run side by side within the limits, high priority first, never two to one place', () async {
    lab.settings = lab.settings.copyWith(transferConcurrency: 3, transferMaxDownloads: 2);
    await lab.app.quit();
    lab.launch();
    final conn = await lab.app.connect()
      ..retain();
    final hashes = {for (var i = 0; i < 5; i++) 'f$i': writeRandom(lab.r('f$i'), 6 * _mb)};
    var most = 0;
    final started = <String>[];
    lab.queue.addListener(() {
      final running = lab.queue.tasks.where((t) => t.status == TransferStatus.running).toList();
      if (running.length > most) most = running.length;
      for (final t in running.reversed) {
        if (!started.contains(t.name)) started.add(t.name);
      }
    });
    final tasks = [for (final name in hashes.keys) lab.download(name, conn)];
    lab.queue.setPriority(tasks[4], TransferPriority.high);
    lab.queue.move(tasks[3], 1);
    expect(lab.queue.waiting.map((t) => t.name), ['f4', 'f3', 'f2']);
    expect(lab.download('f2', conn), same(tasks[2]), reason: 'a double click adds nothing');
    for (final t in tasks) {
      await expectCompleted(t);
    }
    expect(most, 2);
    expect(started, ['f0', 'f1', 'f4', 'f3', 'f2']);
    hashes.forEach((name, hash) => expect(sha(lab.l(name)), hash));

    // Two sources for one destination: one after the other.
    writeRandom(lab.r('a'), 3 * _mb);
    writeRandom(lab.r('b'), 3 * _mb);
    TransferTask to(String name) => lab.queue.enqueue(
      direction: TransferDirection.download,
      localPath: lab.l('same'),
      remotePath: lab.r(name),
      isDirectory: false,
      connection: conn,
    );
    final first = to('a'), second = to('b');
    expect((first.status, second.status), (TransferStatus.running, TransferStatus.queued));
    lab.queue.addListener(() {
      if (second.status == TransferStatus.running) expect(first.isFinished, isTrue);
    });
    await waitFor(() => second.status != TransferStatus.queued);
    await expectCompleted(first);
    await expectCompleted(second);
    expect(sha(lab.l('same')), sha(lab.r('b')));
  });

  /// Names that need care, an empty folder, links, modes and times.
  void makeTree(String root) {
    for (final name in ["it's \$(here) \"q\".txt", '-rf', 'naïve ünï 日本.txt', ' space ', 'new\nline']) {
      File(p.join(root, 'odd', name))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('content of $name');
    }
    Directory(p.join(root, 'empty/deeper')).createSync(recursive: true);
    File(p.join(root, 'zero')).writeAsStringSync('');
    File(p.join(root, 'run.sh')).writeAsStringSync('#!/bin/sh\n');
    chmod(p.join(root, 'run.sh'), '755');
    File(p.join(root, 'secret')).writeAsStringSync('s');
    chmod(p.join(root, 'secret'), '600');
    for (var i = 0; i < 40; i++) {
      File(p.join(root, 'many/$i.txt'))
        ..parent.createSync()
        ..writeAsStringSync('$i' * i);
    }
    writeRandom(p.join(root, 'big.bin'), 3 * _mb);
    Directory(p.join(root, 'empty')).statSync();
    expect(Process.runSync('touch', ['-d', '2019-05-06 07:08:09', p.join(root, 'odd')]).exitCode, 0);
  }

  void expectSameTree(String from, String to, {Set<String> without = const {}}) {
    Map<String, String> read(String root) => {
      for (final e in Directory(root).listSync(recursive: true, followLinks: false))
        // Reading the pipe would never end.
        if (!without.contains(p.relative(e.path, from: root)))
          p.relative(e.path, from: root): e is File ? sha(e.path) : 'dir',
    };
    expect(read(to), read(from));
  }

  for (final up in [false, true]) {
    test('14. a folder is ${up ? 'uploaded' : 'downloaded'} with all in it, and what is left out is said', () async {
      final from = up ? lab.l('tree') : lab.r('tree'), to = up ? lab.r('tree') : lab.l('tree');
      Directory(from).createSync();
      makeTree(from);
      Link(p.join(from, 'dangling')).createSync('/nowhere');
      Link(p.join(from, 'folder-link')).createSync(p.join(from, 'many'));
      Process.runSync('mkfifo', [p.join(from, 'pipe')]);
      final conn = await lab.app.connect();
      final task = up ? lab.upload('tree', conn, dir: true) : lab.download('tree', conn, dir: true);
      await expectCompleted(task);
      final left = {'dangling', 'folder-link', 'pipe'};
      expect(task.skipped.map((s) => p.basename(s.path)), unorderedEquals(left));
      expectSameTree(from, to, without: left);
      expect(modeOf(p.join(to, 'secret')), int.parse('600', radix: 8));
      if (up) expect(modeOf(p.join(to, 'run.sh')) & 0x40, 0x40, reason: 'a program stays one');
      expect(Directory(p.join(to, 'odd')).statSync().modified, DateTime(2019, 5, 6, 7, 8, 9));
      expect((task.filesTotal, task.filesDone), (49, 49));
      expect(task.files.every((f) => f.status == TransferFileStatus.skipped), isTrue, reason: 'memory is given back');
    });

    test('14. a file of a folder that fails does not stop the others ($up), and Retry does only it', () async {
      final from = up ? lab.l('tree') : lab.r('tree');
      for (final n in ['a', 'b', 'c']) {
        writeRandom(p.join(from, n), 200000);
      }
      // As root nothing is unreadable, so something is in the way instead.
      final to = up ? lab.r('tree') : lab.l('tree');
      Directory(p.join(to, 'b')).createSync(recursive: true);
      final conn = await lab.app.connect();
      final task = up ? lab.upload('tree', conn, dir: true) : lab.download('tree', conn, dir: true);
      await waitFor(() => task.isFinished);
      expect((task.status, task.failure!.kind), (TransferStatus.failed, TransferFailureKind.partly));
      expect(task.error, startsWith('1 of 3 files could not be copied: '));
      expect((task.filesDone, task.failedFiles.single.path), (2, 'b'));
      expect(sha(p.join(to, 'c')), sha(p.join(from, 'c')));
      Directory(p.join(to, 'b')).deleteSync();
      lab.relay.reset();
      lab.queue.retry(task);
      await waitFor(() => task.isActive);
      await expectCompleted(task);
      expectSameTree(from, to);
      expect(up ? lab.relay.up : lab.relay.down, lessThan(300000), reason: 'only the one that failed');
    });

    test(
      '15. an interrupted folder ${up ? 'upload' : 'download'} goes on after a crash, in the middle of a file',
      () async {
        final from = up ? lab.l('tree') : lab.r('tree'), to = up ? lab.r('tree') : lab.l('tree');
        Directory(from).createSync();
        makeTree(from);
        for (var i = 0; i < 4; i++) {
          writeRandom(p.join(from, 'x$i.bin'), 5 * _mb);
        }
        final cut = lab.relay.cutAfter(
          downBytes: up ? null : 14 * _mb,
          upBytes: up ? 14 * _mb : null,
          thenRefuse: true,
        );
        final conn = await lab.app.connect();
        up ? lab.upload('tree', conn, dir: true) : lab.download('tree', conn, dir: true);
        await cut;
        // A second of progress may not have been stored in a crash.
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        await lab.app.crash();
        lab.launch();
        await lab.queue.restore();
        final task = lab.queue.tasks.single;
        expect((task.status, task.planned), (TransferStatus.interrupted, true));
        expect(task.filesDone, greaterThan(0));
        lab.relay
          ..refuse = false
          ..reset();
        lab.queue.resume(task);
        await expectCompleted(task);
        expectSameTree(from, to);
        expect(TransferLab.partials(to), isEmpty);
        expect(up ? lab.relay.up : lab.relay.down, lessThan(14 * _mb), reason: 'of 23 MB, 14 had crossed');
      },
    );
  }

  group('16. checksums', () {
    for (final up in [false, true]) {
      test('${up ? 'an upload' : 'a download'} is verified with SHA-256 when asked for', () async {
        writeRandom((up ? lab.l : lab.r)("it's a.bin"), 2 * _mb);
        final conn = await lab.app.connect();
        final task = (up ? lab.upload : lab.download)(
          "it's a.bin",
          conn,
          options: const TransferOptions(verifyChecksum: true),
        );
        await expectCompleted(task);
        expect(task.verification, TransferVerification.sha256);
      });
    }

    test('are not claimed when the app may run no commands on the server', () async {
      final repo = lab.app.container.read(connectionRepositoryProvider);
      await repo.upsert((await repo.getAll()).single.copyWith(executionPolicy: ExecutionPolicy.off));
      writeRandom(lab.r('a.bin'), 100);
      final task = lab.download('a.bin', await lab.app.connect(), options: const TransferOptions(verifyChecksum: true));
      await expectCompleted(task);
      expect(task.verification, TransferVerification.sizeOnly);
    });

    test('that differ leave the destination alone', () async {
      // Whatever the server says it is, it is not this.
      final bin = Directory(p.join(lab.dir.path, 'bin'))..createSync();
      File(p.join(bin.path, 'sha256sum')).writeAsStringSync('#!/bin/sh\necho ${'0' * 64}  -\n');
      chmod(p.join(bin.path, 'sha256sum'), '755');
      final other = await TestSshd.start(extraConfig: ['SetEnv PATH=${bin.path}:/usr/bin:/bin']);
      addTearDown(other.dispose);
      final lying = await TransferLab.start(other);
      addTearDown(lying.dispose);
      writeRandom(lying.r('a.bin'), 1000);
      File(lying.l('a.bin')).writeAsStringSync('mine');
      final events = <TransferEventKind>[];
      lying.queue.events.listen((e) => events.add(e.kind));
      final task = lying.download(
        'a.bin',
        await lying.app.connect(),
        options: const TransferOptions(verifyChecksum: true),
      );
      await waitFor(() => task.isFinished);
      expect(task.failure!.kind, TransferFailureKind.checksumMismatch);
      expect(File(lying.l('a.bin')).readAsStringSync(), 'mine');
      await waitFor(() => events.contains(TransferEventKind.integrityFailed));
    });
  });

  group('17. recovery', () {
    test('waits longer each time, and gives up after the attempts allowed', () async {
      lab.settings = lab.settings.copyWith(transferReconnectAttempts: 2);
      await lab.app.quit();
      lab.launch();
      writeRandom(lab.r('a.bin'), 20 * _mb);
      final cut = lab.relay.cutAfter(downBytes: 5 * _mb, thenRefuse: true);
      final task = lab.download('a.bin', await lab.app.connect());
      await cut;
      final before = lab.relay.accepted;
      await waitFor(() => task.phase == TransferPhase.waitingToReconnect);
      expect((task.reconnectAttempt, task.reconnectAttempts), (1, 2));
      expect(task.retryAt, isNotNull);
      await waitFor(() => task.phase == TransferPhase.needsAttention);
      expect(task.error, 'Could not reconnect after 2 attempts.');
      expect(lab.relay.accepted - before, 2);
      expect(task.status, TransferStatus.interrupted);
      lab.relay.refuse = false;
      lab.queue.resume(task);
      await expectCompleted(task);
    });

    test('a file server that ends while the connection lives is started again', () async {
      final hash = writeRandom(lab.r('a.bin'), 60 * _mb);
      final conn = await lab.app.connect();
      final task = lab.download('a.bin', conn);
      await waitFor(() => task.transferredBytes > 2 * _mb);
      // Only the ones that belong to this server.
      final pids = Process.runSync('pgrep', ['-f', 'sftp-server']).stdout.toString().trim().split('\n');
      final mine = pids.where((pid) => _descendsFrom(int.parse(pid), sshd.pid));
      expect(mine, isNotEmpty);
      expect(Process.runSync('kill', ['-9', ...mine]).exitCode, 0);
      await expectCompleted(task);

      expect(lab.relay.accepted, 1, reason: 'over the same connection');
      expect(sha(lab.l('a.bin')), hash);
    });

    test('a connection that goes silent counts as lost', () async {
      final hash = writeRandom(lab.r('a.bin'), 20 * _mb);
      final container = lab.app.container;
      final queue = TransferQueue(
        connections: container.read(transferConnectionsProvider),
        settings: const TransferSettings(reconnectDelay: Duration(seconds: 1)),
        stallLimit: const Duration(seconds: 1),
        pingLimit: const Duration(seconds: 1),
      );
      addTearDown(queue.dispose);
      final task = queue.enqueue(
        direction: TransferDirection.download,
        localPath: lab.l('a.bin'),
        remotePath: lab.r('a.bin'),
        isDirectory: false,
        connection: await lab.app.connect(),
      );
      await waitFor(() => task.transferredBytes > _mb);
      lab.relay.frozen = true;
      await waitFor(() => task.status == TransferStatus.interrupted);
      expect(task.failure!.detail ?? task.error, isNotNull);
      lab.relay
        ..frozen = false
        ..cut();
      await expectCompleted(task);
      expect(sha(lab.l('a.bin')), hash);
    });

    test('an explicit disconnect is not undone, and connecting again continues', () async {
      final hash = writeRandom(lab.r('a.bin'), 60 * _mb);
      final conn = await lab.app.connect();
      final task = lab.download('a.bin', conn);
      await waitFor(() => task.transferredBytes > _mb);
      await conn.close();
      await waitFor(() => task.status == TransferStatus.interrupted);
      expect(task.failure!.kind, TransferFailureKind.disconnected);
      final before = lab.relay.accepted;
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(lab.relay.accepted, before);
      expect(task.isRecovering, isFalse);
      await lab.app.connect();
      await expectCompleted(task);
      expect(sha(lab.l('a.bin')), hash);
    });

    test('a changed host key stops it without a question, until the user resumes', () async {
      final own = await TestSshd.start();
      addTearDown(own.dispose);
      final it = await TransferLab.start(own);
      addTearDown(it.dispose);
      final hash = writeRandom(it.r('a.bin'), 20 * _mb);
      final cut = it.relay.cutAfter(downBytes: 8 * _mb, thenRefuse: true);
      final task = it.download('a.bin', await it.app.connect());
      await cut;
      await own.rotateHostKey();
      it.relay.refuse = false;
      await waitFor(() => task.phase == TransferPhase.needsAttention);
      expect(task.failure!.kind, TransferFailureKind.hostKey);
      expect(it.app.interaction.hostKeyRequests, hasLength(1), reason: 'the first connection only');
      final before = it.relay.accepted;
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(it.relay.accepted, before, reason: 'no more attempts by itself');
      it.queue.resumeAll();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(it.relay.accepted, before, reason: 'the other server is looked at by itself, not among many');
      it.queue.resume(task);
      await expectCompleted(task);
      expect(it.app.interaction.hostKeyRequests, hasLength(2), reason: 'the user was asked, and accepted');
      expect(sha(it.l('a.bin')), hash);
    });

    test('a login that needs the user is not tried again and again', () async {
      writeRandom(lab.r('a.bin'), 20 * _mb);
      final cut = lab.relay.cutAfter(downBytes: 8 * _mb, thenRefuse: true);
      final task = lab.download('a.bin', await lab.app.connect());
      await cut;
      await waitFor(() => task.status == TransferStatus.interrupted);
      // The saved connection now asks for a password that is not saved.
      final repo = lab.app.container.read(connectionRepositoryProvider);
      await repo.upsert((await repo.getAll()).single.copyWith(authMethod: AuthMethod.password, keyId: () => null));
      lab.relay.refuse = false;
      await waitFor(() => task.phase == TransferPhase.needsAttention);
      expect(task.failure!.kind, TransferFailureKind.signInNeeded);
      expect(task.error, 'Signing in to lab needs your password.');
      expect(lab.app.interaction.passwordRequests, 0, reason: 'no dialog came up by itself');
    });

    test('a drop while the file is put in place neither loses nor doubles it', () async {
      // Cut at many points around the end of the last bytes.
      for (var i = 0; i < 6; i++) {
        final hash = writeRandom(lab.l('f$i'), 300000);
        File(lab.r('f$i')).writeAsStringSync('old $i');
        final conn = await lab.app.connect();
        final cut = lab.relay.cutAfter(upBytes: 300000 + 3000 + i * 160);
        final task = lab.upload('f$i', conn);
        await Future.any([cut, task.done]);
        await expectCompleted(task);
        lab.relay.cut();
        expect(sha(lab.r('f$i')), hash);
        expect(lab.remotePartials, isEmpty);
      }
    });
  });

  test('17. a server that cannot replace in one step still gets the file, and keeps the old one until then', () async {
    final plain = await TestSshd.start(
      extraConfig: ['Match all', 'ForceCommand /usr/lib/openssh/sftp-server -P posix-rename'],
    );
    addTearDown(plain.dispose);
    final it = await TransferLab.start(plain);
    addTearDown(it.dispose);
    final hash = writeRandom(it.l('a.bin'), 100000);
    File(it.r('a.bin')).writeAsStringSync('old');
    final task = it.upload('a.bin', await it.app.connect());
    await expectCompleted(task);
    expect(sha(it.r('a.bin')), hash);
    expect(Directory(it.r('')).listSync().map((e) => p.basename(e.path)), ['a.bin']);
  }, skip: File('/usr/lib/openssh/sftp-server').existsSync() ? null : 'sftp-server is elsewhere');

  test('18. the whole queue comes back: order, states, options, history and reasons', () async {
    writeRandom(lab.r('big.bin'), 40 * _mb);
    for (final n in ['q1', 'q2', 'p', 'done']) {
      File(lab.r(n)).writeAsStringSync(n);
    }
    lab.queue.settings = const TransferSettings(maxConcurrent: 1);
    final conn = await lab.app.connect()
      ..retain();
    await expectCompleted(lab.download('done', conn));
    final missing = lab.download('missing', conn);
    await waitFor(() => missing.isFinished);
    final big = lab.download('big.bin', conn, options: const TransferOptions(verifyChecksum: true));
    lab.download('q1', conn);
    final q2 = lab.download('q2', conn);
    final paused = lab.download('p', conn);
    await lab.queue.pause(paused);
    lab.queue.setPriority(q2, TransferPriority.high);
    await waitFor(() => big.transferredBytes > _mb);
    await lab.app.quit();

    lab.launch();
    await lab.queue.restore();
    final byName = {for (final t in lab.queue.tasks) t.name: t};
    expect(lab.queue.tasks.map((t) => t.name), ['p', 'q2', 'q1', 'big.bin', 'missing', 'done']);
    expect(
      {for (final t in lab.queue.tasks) t.name: t.status},
      {
        'done': TransferStatus.completed,
        'missing': TransferStatus.failed,
        'big.bin': TransferStatus.interrupted,
        'q1': TransferStatus.interrupted,
        'q2': TransferStatus.interrupted,
        'p': TransferStatus.paused,
      },
    );
    expect(byName['missing']!.failure!.kind, TransferFailureKind.notFound);
    expect(byName['big.bin']!.options.verifyChecksum, isTrue);
    expect(byName['big.bin']!.transferredBytes, greaterThan(_mb));
    expect(byName['q2']!.priority, TransferPriority.high);
    expect(lab.queue.activeCount, 0);
    // As when the setting says to go on at the start of the app.
    lab.queue.continueLastSession();
    for (final n in ['big.bin', 'q1', 'q2']) {
      await expectCompleted(byName[n]!);
    }
    expect(byName['p']!.status, TransferStatus.paused, reason: 'what the user paused stays paused');
    expect(sha(lab.l('big.bin')), sha(lab.r('big.bin')));
  });

  test('a paused transfer gives its connection back and goes on where it was', () async {
    final hash = writeRandom(lab.r('a.bin'), 40 * _mb);
    final conn = await lab.app.connect();
    final task = lab.download('a.bin', conn);
    await waitFor(() => task.transferredBytes > _mb);
    await lab.queue.pause(task);
    expect((task.status, task.bytesPerSecond, task.remaining), (TransferStatus.paused, 0, null));
    final had = lab.localPartials.single.lengthSync();
    await conn.closed.timeout(const Duration(seconds: 5));
    lab.relay.reset();
    lab.queue.resume(task);
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);
    expectOnlyRest(lab.relay.down, 40 * _mb - had);
  });

  test('a quick connection cannot be opened again, and says so; connecting again continues', () async {
    final env = lab.app.container;
    final hash = writeRandom(lab.r('a.bin'), 20 * _mb);
    final profile = (await env.read(connectionRepositoryProvider).getAll()).single;
    final saved = await env.read(targetResolverProvider).resolve(profile, env.read(settingsProvider));
    final quick = SshTarget(
      label: 'quick',
      host: saved.host,
      port: saved.port,
      username: saved.username,
      authMethod: saved.authMethod,
      keyId: saved.keyId,
    );
    final conn = await env.read(connectionManagerProvider).connect(quick, ScriptedInteraction());
    final cut = lab.relay.cutAfter(downBytes: 8 * _mb);
    final task = lab.download('a.bin', conn);
    await cut;
    await waitFor(() => task.status == TransferStatus.interrupted);
    expect(task.isRecovering, isFalse);
    expect(task.error, contains('not a saved one'));
    expect(task.failure!.action, startsWith('Connect to '));
    await env.read(connectionManagerProvider).connect(quick, ScriptedInteraction());
    await expectCompleted(task);
    expect(sha(lab.l('a.bin')), hash);
  });

  test('transferFile copies one file and tells how it went', () async {
    final conn = await lab.app.connect();
    conn.retain();
    File(lab.l('a.txt')).writeAsStringSync('v2');
    File(lab.r('a.txt')).writeAsStringSync('v1');
    Future<TransferOutcome> put(TransferConflictPolicy policy, {String source = 'a.txt'}) => lab.queue.transferFile(
      direction: TransferDirection.upload,
      source: lab.l(source),
      target: lab.r('a.txt'),
      connection: conn,
      conflict: policy,
    );
    var outcome = await put(TransferConflictPolicy.skip);
    expect((outcome.isCompleted, outcome.wasSkipped), (true, true));
    expect(File(lab.r('a.txt')).readAsStringSync(), 'v1');
    outcome = await put(TransferConflictPolicy.overwrite);
    expect((outcome.isCompleted, outcome.wasSkipped), (true, false));
    expect(File(lab.r('a.txt')).readAsStringSync(), 'v2');
    outcome = await put(TransferConflictPolicy.overwrite, source: 'nothing');
    expect((outcome.status, outcome.failure!.kind), (TransferStatus.failed, TransferFailureKind.notFound));
    await conn.release();
  });
}

bool _descendsFrom(int pid, int ancestor) {
  var at = pid;
  while (at > 1) {
    if (at == ancestor) return true;
    final stat = File('/proc/$at/stat');
    if (!stat.existsSync()) return false;
    final text = stat.readAsStringSync();
    at = int.parse(text.substring(text.lastIndexOf(')') + 2).split(' ')[1]);
  }
  return false;
}
