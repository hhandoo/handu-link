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
import 'package:path/path.dart' as p;

import '../support/test_sshd.dart';
import '../support/transfer_harness.dart';

const _mb = 1 << 20;

/// What transfers must never do, whatever happened while they were stopped:
/// go on at another server, or harm a file that is not theirs.
void main() {
  if (!TestSshd.available) {
    test('transfer safety', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }

  late TestSshd sshd;
  late TransferLab lab;

  setUpAll(() async => sshd = await TestSshd.start());
  tearDownAll(() async => sshd.dispose());
  setUp(() async => lab = await TransferLab.start(sshd));
  tearDown(() => lab.dispose());

  Future<void> ended(TransferTask task) =>
      waitFor(() => task.isFinished, describe: () => '${task.status} ${task.phase} ${task.error}');

  /// Stops [task] once more than [bytes] have arrived.
  Future<void> stopAt(TransferTask task, int bytes) async {
    await waitFor(() => task.transferredBytes > bytes);
    await lab.queue.pause(task);
  }

  /// The upload cannot tell the server its file is in place: as after a
  /// crash between the rename and noting it.
  void asIfPlaced(TransferTask task) {
    final f = task.files.single..status = TransferFileStatus.finishing;
    f.transferred = f.size;
  }

  test('of two transfers of one saved connection, only the one that began where it leads now goes on', () async {
    final repo = lab.app.container.read(connectionRepositoryProvider);
    writeRandom(lab.r('old.bin'), 24 * _mb);
    final hash = writeRandom(lab.r('new.bin'), 24 * _mb);
    final old = lab.download('old.bin', await lab.app.connect());
    await waitFor(() => old.transferredBytes > _mb);
    // The record is given another address while the first one runs.
    await repo.upsert((await repo.getAll()).single.copyWith(host: 'localhost'));
    final now = lab.download('new.bin', await lab.app.connect());
    await waitFor(() => now.transferredBytes > _mb);
    lab.relay.cut();
    await expectCompleted(now);
    expect(sha(lab.l('new.bin')), hash);
    await waitFor(() => !old.isRecovering);
    expect(old.status, TransferStatus.interrupted, reason: 'nobody has agreed to the other address');
    expect(old.failure!.kind, TransferFailureKind.serverChanged);
  });

  test('a link put in the place of a partial file on the server is never written through', () async {
    writeRandom(lab.l('a.bin'), 24 * _mb);
    final other = writeRandom(lab.r('other.bin'), 6 * _mb);
    final task = lab.upload('a.bin', await lab.app.connect());
    await stopAt(task, 4 * _mb);
    final partial = lab.remotePartials.single.path;
    File(partial).deleteSync();
    Link(partial).createSync(lab.r('other.bin'));
    lab.queue.resume(task);
    await ended(task);
    expect(sha(lab.r('other.bin')), other);
    expect(task.status, TransferStatus.completed);
    expect(sha(lab.r('a.bin')), sha(lab.l('a.bin')));
    expect(FileSystemEntity.isLinkSync(lab.r('a.bin')), isFalse);
  });

  group('a link of someone else in a folder all may write to', () {
    late TransferTask task;
    late File secret;

    Future<bool> prepare(int owner) async {
      final shared = Directory(lab.r('shared'))..createSync();
      chmod(shared.path, '1777');
      secret = File(lab.r('secret.txt'))..writeAsStringSync('mine');
      final link = p.join(shared.path, 'a.txt');
      Link(link).createSync(secret.path);
      if (Process.runSync('chown', ['-h', '$owner', link]).exitCode != 0) return false;
      Directory(lab.l('shared')).createSync();
      File(lab.l('shared/a.txt')).writeAsStringSync('new content');
      task = lab.upload('shared/a.txt', await lab.app.connect());
      await ended(task);
      return true;
    }

    test('is not followed', () async {
      if (!await prepare(65534)) return markTestSkipped('needs to run as root');
      expect(secret.readAsStringSync(), 'mine');
      expect(task.status, TransferStatus.failed);
      expect(task.error, contains('belongs to another user'));
    });

    test('but one of the user is', () async {
      if (!await prepare(0)) return markTestSkipped('needs to run as root');
      expect(task.status, TransferStatus.completed, reason: '${task.error}');
      expect(secret.readAsStringSync(), 'new content');
    });
  });

  for (final up in [true, false]) {
    final way = up ? 'upload' : 'download';
    String source(String n) => up ? lab.l(n) : lab.r(n);
    String target(String n) => up ? lab.r(n) : lab.l(n);

    group('${up ? 'an' : 'a'} $way that continues a file of the user', () {
      late TransferTask task;
      late Uint8List whole;

      setUp(() async {
        whole = randomBytes(24 * _mb);
        File(source('a.bin')).writeAsBytesSync(whole);
        File(target('a.bin')).writeAsBytesSync(whole.sublist(0, 2 * _mb));
        const options = TransferOptions(conflict: TransferConflictPolicy.resume);
        // Stays open, so that what is on the server can be seen to at once.
        final on = await lab.app.connect()
          ..retain();
        task = up ? lab.upload('a.bin', on, options: options) : lab.download('a.bin', on, options: options);
        await stopAt(task, 8 * _mb);
        expect(task.files.single.appendFrom, 2 * _mb);
        // Writes that were on their way still arrive.
        for (var size = -1; size != File(target('a.bin')).lengthSync();) {
          size = File(target('a.bin')).lengthSync();
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
      });

      test('keeps what the user has added to it since', () async {
        File(target('a.bin')).writeAsStringSync('added by hand', mode: FileMode.append);
        final now = sha(target('a.bin'));
        lab.queue.resume(task);
        await ended(task);
        expect(task.failure?.kind, TransferFailureKind.damagedPartial);
        expect(sha(target('a.bin')), now);
        await lab.queue.remove(task);
        expect(sha(target('a.bin')), now, reason: 'it is no longer what the transfer wrote');
      });

      test('leaves alone a file that has taken its place', () async {
        final other = writeRandom(target('a.bin'), 30 * _mb);
        await lab.queue.cancel(task);
        expect(sha(target('a.bin')), other);
      });

      test('gives it back as it was when it is cancelled', () async {
        await lab.queue.cancel(task);
        expect(File(target('a.bin')).readAsBytesSync(), whole.sublist(0, 2 * _mb));
      });

      test('goes on to the end', () async {
        lab.queue.resume(task);
        await expectCompleted(task);
        expect(sha(target('a.bin')), sha(source('a.bin')));
      });
    });

    for (final keepTimes in [true, false]) {
      test(
        '${up ? 'an' : 'a'} $way is not called done because the old file has the same size (times kept: $keepTimes)',
        () async {
          final hash = writeRandom(source('a.bin'), 16 * _mb);
          writeRandom(target('a.bin'), 16 * _mb);
          final options = TransferOptions(preserveTimestamps: keepTimes);
          final on = await lab.app.connect();
          final task = up ? lab.upload('a.bin', on, options: options) : lab.download('a.bin', on, options: options);
          await stopAt(task, 2 * _mb);
          for (final f in up ? lab.remotePartials : lab.localPartials) {
            f.deleteSync();
          }
          asIfPlaced(task);
          lab.queue.resume(task);
          await expectCompleted(task);
          expect(sha(target('a.bin')), hash);
        },
      );

      test(
        '${up ? 'an' : 'a'} $way that was put in place before a crash is not done again (times kept: $keepTimes)',
        () async {
          final hash = writeRandom(source('a.bin'), 16 * _mb);
          writeRandom(target('a.bin'), 16 * _mb);
          final options = TransferOptions(preserveTimestamps: keepTimes);
          final on = await lab.app.connect();
          final task = up ? lab.upload('a.bin', on, options: options) : lab.download('a.bin', on, options: options);
          await stopAt(task, 2 * _mb);
          for (final f in up ? lab.remotePartials : lab.localPartials) {
            f.deleteSync();
          }
          File(target('a.bin')).writeAsBytesSync(File(source('a.bin')).readAsBytesSync());
          asIfPlaced(task);
          lab.relay.reset();
          lab.queue.resume(task);
          await expectCompleted(task);
          expect(sha(target('a.bin')), hash);
          expect(lab.relay.up + lab.relay.down, lessThan(2 * _mb));
        },
      );
    }
  }

  for (final (what, path, name) in [
    ('path', '../outside.bin', null),
    ('path', '/etc/outside.bin', null),
    ('name', 'a.bin', '../outside.bin'),
  ]) {
    test('a stored file whose $what leads out of the folder is not used ($path)', () async {
      writeRandom(lab.r('d/a.bin'), 12 * _mb);
      File(lab.l('outside.bin')).writeAsStringSync('mine');
      final task = lab.download('d', await lab.app.connect(), dir: true);
      await stopAt(task, _mb);
      await lab.queue.flush();
      await lab.app.db.customStatement(
        'UPDATE transfer_files SET path = ?, target_name = ?, append_from = 1, transferred = 4 WHERE is_directory = 0',
        [path, name],
      );
      await lab.app.quit();
      lab.launch();
      await lab.queue.restore();
      final again = lab.queue.tasks.single;
      await lab.queue.cancel(again);
      expect(File(lab.l('outside.bin')).readAsStringSync(), 'mine');
      expect(File(lab.l('d/a.bin')).existsSync(), isFalse);
    });
  }

  test('a cancelled upload can be retried while its partial file is removed at last', () async {
    final hash = writeRandom(lab.l('a.bin'), 20 * _mb);
    final cut = lab.relay.cutAfter(upBytes: 8 * _mb, thenRefuse: true);
    final task = lab.upload('a.bin', await lab.app.connect());
    await cut;
    await waitFor(() => task.status == TransferStatus.interrupted);
    await lab.queue.cancel(task);
    expect(task.discardPending, isTrue);
    lab.relay.refuse = false;
    // The connection that comes up is what the removal waits for.
    late final StreamSubscription<void> changes;
    changes = lab.app.container.read(connectionManagerProvider).changes.listen((_) {
      lab.queue.retry(task);
      unawaited(changes.cancel());
    });
    await lab.app.connect();
    await waitFor(() => !task.isFinished);
    await expectCompleted(task);
    expect(sha(lab.r('a.bin')), hash);
    expect(lab.remotePartials, isEmpty);
  });
}
