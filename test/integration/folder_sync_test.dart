@Tags(['integration'])
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/folder_compare.dart';
import 'package:handu_link/features/sftp/folder_sync.dart';
import 'package:handu_link/features/sftp/folder_walk.dart';
import 'package:handu_link/features/sftp/remote_fs.dart';
import 'package:handu_link/features/sftp/sync_plan.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/ssh/ssh_connection.dart';
import 'package:path/path.dart' as p;

import '../support/test_sshd.dart';
import '../support/transfer_harness.dart';

final _noon = DateTime(2024, 5, 6, 12);

/// One connection to the server of a lab, comparing its two folders.
class _Pair {
  _Pair(this.lab, this.connection, this.remote);
  final TransferLab lab;
  final SshConnection connection;
  final RemoteFileSource remote;

  static Future<_Pair> open(TransferLab lab) async {
    // In use for as long as the file browser shows it.
    final conn = (await lab.app.connect())..retain();
    return _Pair(lab, conn, RemoteFileSource(RemoteFs.over(conn, await conn.sftp())));
  }

  FolderSyncs get syncs => lab.app.container.read(folderSyncProvider.notifier);

  Future<FolderComparison> compare({bool? ignoreCase}) async => (await compareFolders(
    local: const LocalFileSource(),
    localRoot: p.normalize(lab.l('')),
    remote: remote,
    remoteRoot: p.normalize(lab.r('')),
    cancellation: SizeCancellation(),
    ignoreCase: ignoreCase,
  ))!;

  SyncPlan plan(FolderComparison c, SyncDirection direction, {bool mirror = false}) =>
      SyncPlan.of(c, direction, chosen: {for (final d in c.differences) d.path}, mirror: mirror);

  Future<SyncProgress> run(SyncPlan plan, {Set<SyncAction>? selected, int? confirmed}) => syncs.start(
    plan: plan,
    selected: selected ?? plan.usual,
    local: const LocalFileSource(),
    remote: remote,
    connection: connection,
    confirmedDeletions: confirmed ?? plan.totals(selected ?? plan.usual).deletions,
  );

  Future<FolderComparison?> contents(FolderComparison c, {bool may = true}) =>
      compareContents(c, connection: connection, mayRunCommands: may, cancellation: SizeCancellation());
}

void _write(String path, String text, [int seconds = 0]) => File(path)
  ..parent.createSync(recursive: true)
  ..writeAsStringSync(text)
  ..setLastModifiedSync(_noon.add(Duration(seconds: seconds)));

/// Everything below [root], files with their contents.
Map<String, String?> _tree(String root) => {
  for (final e in Directory(root).listSync(recursive: true, followLinks: false))
    p.relative(e.path, from: root): e is File ? e.readAsStringSync() : null,
};

/// Comparing and synchronising two folders, against a real OpenSSH server.
void main() {
  if (!TestSshd.available) {
    test('folder synchronisation', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }

  late TestSshd sshd;
  late TransferLab lab;
  late _Pair it;

  setUpAll(() async => sshd = await TestSshd.start());
  tearDownAll(() async => sshd.dispose());
  setUp(() async {
    lab = await TransferLab.start(sshd);
    it = await _Pair.open(lab);
  });
  tearDown(() => lab.dispose());

  void here(String name, String text, [int seconds = 0]) => _write(lab.l(name), text, seconds);
  void there(String name, String text, [int seconds = 0]) => _write(lab.r(name), text, seconds);
  Map<String, DifferenceKind> kinds(FolderComparison c) => {for (final d in c.differences) d.path: d.kind};

  /// Differences of every kind that can be synchronised.
  void differ() {
    here('same', 'same', 1);
    there('same', 'same');
    here('newer here', 'from here', 60);
    there('newer here', 'server');
    here('newer there', 'here');
    there('newer there', 'from the server', 60);
    here('only/here/a', 'a');
    Directory(lab.l('empty')).createSync();
    there('mine/b', 'b');
  }

  Future<void> expectClean(SyncDirection direction, {bool mirror = false}) async {
    final again = await it.compare();
    expect(it.plan(again, direction, mirror: mirror).isEmpty, isTrue, reason: '${kinds(again)}');
  }

  test('uploading changes, and nothing is left to do after it', () async {
    differ();
    final plan = it.plan(await it.compare(), SyncDirection.upload);
    final all = plan.copies.toSet();
    final t = plan.totals(all);
    expect((t.uploads, t.replaced, t.folders, t.deletions), (3, 2, 3, 0));
    final done = await it.run(plan, selected: all);
    expect((done.copied, done.done, done.failed, done.running), (3, 6, 0, false));
    expect(_tree(lab.r('')), {
      'same': 'same',
      'newer here': 'from here',
      'newer there': 'here',
      'only': null,
      'only/here': null,
      'only/here/a': 'a',
      'empty': null,
      'mine': null,
      'mine/b': 'b',
    });
    expect(kinds(await it.compare()).keys, ['mine', 'mine/b']);
    await expectClean(SyncDirection.upload);
    expect(lab.queue.tasks, hasLength(3), reason: 'they are transfers like any other');
    final events = await lab.app.container.read(activityRepositoryProvider).query(const ActivityFilter());
    expect(events.where((e) => e.action == 'sync').single.summary, contains('3 files copied'));
  });

  test('downloading changes, and nothing is left to do after it', () async {
    differ();
    final plan = it.plan(await it.compare(), SyncDirection.download);
    expect([for (final a in plan.usual) a.path], ['mine', 'mine/b', 'newer there']);
    expect((await it.run(plan)).failed, 0);
    expect(File(lab.l('newer there')).readAsStringSync(), 'from the server');
    expect(File(lab.l('newer here')).readAsStringSync(), 'from here', reason: 'a newer file was not ticked');
    expect(File(lab.l('mine/b')).lastModifiedSync(), _noon);
    expect(kinds(await it.compare()).keys.toSet(), {'empty', 'newer here', 'only', 'only/here', 'only/here/a'});
  });

  test('both ways the newer one wins, conflicts are listed, and a second run is empty', () async {
    differ();
    here('conflict', 'one');
    there('conflict', 'three');
    final plan = it.plan(await it.compare(), SyncDirection.both);
    expect(plan.undecided.single.path, 'conflict');
    expect((await it.run(plan)).failed, 0);
    expect(_tree(lab.l(''))..remove('conflict'), _tree(lab.r(''))..remove('conflict'));
    expect((File(lab.l('conflict')).readAsStringSync(), File(lab.r('conflict')).readAsStringSync()), ('one', 'three'));
    expect(kinds(await it.compare()), {'conflict': DifferenceKind.otherSize});
    await expectClean(SyncDirection.both);
  });

  test('mirroring deletes what is only at the destination, innermost first', () async {
    here('a', 'a');
    there('old/deep/x', 'x');
    there('old/y', 'y');
    there('z', 'z');
    final plan = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    final done = await it.run(plan);
    expect((done.copied, done.deleted, done.failed, done.notDeleted), (1, 5, 0, null));
    expect(_tree(lab.r('')), {'a': 'a'});
    await expectClean(SyncDirection.upload, mirror: true);

    here('b/c', 'c');
    await it.run(it.plan(await it.compare(), SyncDirection.download, mirror: true));
    expect(_tree(lab.l('')), {'a': 'a'});
  });

  test('nothing is deleted when a copy failed, or when the number was not confirmed', () async {
    here('a', 'a');
    there('z', 'z');
    var plan = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    final unconfirmed = await it.run(plan, confirmed: 0);
    expect((unconfirmed.copied, unconfirmed.deleted), (1, 0));
    expect(unconfirmed.notDeleted, contains('not confirmed'));

    here('b', 'b');
    plan = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    here('b', 'changed since', 9);
    final failed = await it.run(plan);
    expect(failed.failures.single.path, 'b');
    expect(failed.failures.single.message, contains('changed on this computer'));
    expect(failed.deleted, 0);
    expect(failed.notDeleted, contains('not everything was copied'));
    expect(_tree(lab.r('')), {'a': 'a', 'z': 'z'});
  });

  test('a folder that cannot be read is reported and rules out any deletion', () async {
    // Root may read anything, so the server then runs as somebody else.
    final root = Process.runSync('id', ['-u']).stdout.toString().trim() == '0';
    final own = await TestSshd.start(
      extraConfig: [
        if (root)
          'ForceCommand setpriv --reuid=65534 --regid=65534 --clear-groups '
              '${p.join(TestSshd.findRoot()!, 'usr/lib/openssh/sftp-server')}',
      ],
    );
    addTearDown(own.dispose);
    final other = await TransferLab.start(own);
    addTearDown(other.dispose);
    _write(other.r('locked/secret'), 's');
    _write(other.r('extra'), 'e');
    _write(other.l('locked/secret'), 'mine');
    _write(other.l('new'), 'n');
    chmod(other.dir.path, '755');
    chmod(other.r(''), '777');
    chmod(other.r('locked'), '000');
    addTearDown(() => chmod(other.r('locked'), '755'));
    final pair = await _Pair.open(other);
    final c = await pair.compare();
    expect(c.isComplete, isFalse);
    expect(c.unreadableServer, ['locked']);
    expect(kinds(c), {'extra': DifferenceKind.onlyServer, 'new': DifferenceKind.onlyHere});
    final plan = pair.plan(c, SyncDirection.upload, mirror: true);
    expect(plan.deletions, isEmpty);
    expect(SyncPlan.mirrorRefusal(c, SyncDirection.upload), contains('could not be read'));
    expect((await pair.run(plan)).copied, 1);
    expect(File(other.r('extra')).existsSync(), isTrue);
  });

  test('links are neither followed nor replaced, also one that appears later', () async {
    final outside = Directory(p.join(lab.dir.path, 'outside'))..createSync();
    _write(p.join(outside.path, 'x'), 'outside');
    Link(lab.r('link')).createSync(outside.path);
    here('link/x', 'would go outside');
    here('dir/x', 'new');
    there('dir/x', 'old', -60);
    there('gone/x', 'x');
    final c = await it.compare();
    expect(c.leftOut.single, (path: 'link', onServer: true, reason: 'it is a link'));
    expect(kinds(c).keys.toSet(), {'dir/x', 'gone', 'gone/x'});

    final plan = it.plan(c, SyncDirection.upload, mirror: true);
    Directory(lab.r('dir')).renameSync(lab.r('../moved'));
    Link(lab.r('dir')).createSync(outside.path);
    final done = await it.run(plan);
    expect(done.failures.single.message, contains('no longer a folder'));
    expect(File(p.join(outside.path, 'x')).readAsStringSync(), 'outside');

    // The same for deleting: the way leads elsewhere now.
    Link(lab.r('dir')).deleteSync();
    Directory(lab.r('../moved')).renameSync(lab.r('dir'));
    final second = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    Directory(lab.r('gone')).deleteSync(recursive: true);
    Link(lab.r('gone')).createSync(outside.path);
    final deleting = await it.run(second);
    expect(deleting.failed, 2);
    expect(File(p.join(outside.path, 'x')).existsSync(), isTrue);
  });

  test('odd names go over and back unchanged; those that cannot be used here are left out', () async {
    final names = ["it's; \$(touch x) `y`", ' spaces ', 'grün 文件', '-rf', '#%&"q"', 'new\nline'];
    for (final n in names) {
      there('odd/$n', n);
    }
    Process.runSync('sh', ['-c', 'printf x > "\$1/\$(printf "bad\\\\377")"', 'sh', lab.r('')]);
    final c = await it.compare();
    final refused = {for (final l in c.leftOut) l.path};
    expect(refused, hasLength(greaterThan(0)));
    final plan = it.plan(c, SyncDirection.download);
    expect((await it.run(plan)).failed, 0);
    for (final n in names) {
      final file = File(lab.l('odd/$n'));
      expect(file.existsSync(), !refused.contains('odd/$n'), reason: n);
      if (file.existsSync()) expect(file.readAsStringSync(), n);
    }
    expect(refused.where((r) => names.take(5).any((n) => r == 'odd/$n')), isEmpty);
    final checked = await it.contents(await it.compare());
    expect((checked!.content!.different, checked.content!.unavailable), (0, 0));
    await expectClean(SyncDirection.download);
  });

  test('names differing only in case are not mixed up on a computer that cannot tell them apart', () async {
    there('Read', 'one');
    there('read', 'two');
    final c = await it.compare(ignoreCase: true);
    expect(c.differences, isEmpty);
    expect({for (final l in c.leftOut) l.path}, {'Read', 'read'});
  });

  test('what changed after the comparison is left alone: replaced, new and deleted ones', () async {
    here('replace', 'mine', 60);
    there('replace', 'old');
    here('create', 'mine');
    there('extra', 'e');
    final before = await it.compare();
    final plan = it.plan(before, SyncDirection.upload);
    there('replace', 'someone else wrote this', 30);
    there('create', 'as well');
    final done = await it.run(plan);
    expect({for (final f in done.failures) f.path}, {'replace', 'create'});
    expect(_tree(lab.r('')), {'replace': 'someone else wrote this', 'create': 'as well', 'extra': 'e'});
    expect(lab.remotePartials, isEmpty);

    // Only deletions are left: one changed, one has come back here, and a
    // folder has something new in it.
    File(lab.l('replace')).deleteSync();
    File(lab.l('create')).deleteSync();
    there('dir/x', 'x');
    there('fine', 'f');
    final mirror = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    there('extra', 'changed', 5);
    here('create', 'back');
    there('dir/new', 'n');
    final deleted = await it.run(mirror);
    expect({for (final f in deleted.failures) f.path}, {'extra', 'create', 'dir'});
    expect(_tree(lab.r('')), {'extra': 'changed', 'create': 'as well', 'dir': null, 'dir/new': 'n'});
  });

  test('nothing is deleted once the folder it is compared with is gone', () async {
    here('a', 'a');
    there('a', 'a');
    there('b', 'b');
    final plan = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    Directory(lab.l('')).renameSync(p.join(lab.dir.path, 'unplugged'));
    addTearDown(() => Directory(p.join(lab.dir.path, 'unplugged')).renameSync(lab.l('')));
    final done = await it.run(plan);
    expect(done.deleted, 0);
    expect(done.notDeleted, contains('can no longer be read'));
    expect(_tree(lab.r('')), {'a': 'a', 'b': 'b'});
  });

  test('checksums find files that differ behind equal size and time, where they are to be had', () async {
    here('equal', 'abc');
    there('equal', 'abc');
    here('sly', 'abc');
    there('sly', 'abd');
    final c = await it.compare();
    expect(c.differences, isEmpty);
    final refused = await it.contents(c, may: false);
    expect(refused!.content!.unavailable, 2);
    expect(refused.content!.reason, contains('turned off'));
    final checked = (await it.contents(c))!;
    expect(kinds(checked), {'sly': DifferenceKind.otherContent});
    expect((checked.content!.same, checked.content!.unavailable), (1, 0));
    expect(it.plan(checked, SyncDirection.both).undecided.single.path, 'sly');
    await it.run(it.plan(checked, SyncDirection.download));
    expect(File(lab.l('sly')).readAsStringSync(), 'abd');

    lab.relay.cut();
    await it.connection.closed;
    expect((await it.contents(c))!.content!.reason, contains('connection was lost'));
  });

  test('a folder only its owner may open is made that way', () async {
    here('private/a', 'a');
    there('secret/b', 'b');
    chmod(lab.l('private'), '700');
    chmod(lab.r('secret'), '700');
    expect((await it.run(it.plan(await it.compare(), SyncDirection.both))).failed, 0);
    expect((modeOf(lab.r('private')), modeOf(lab.l('secret'))), (0x1C0, 0x1C0));
  });

  test('stopping cancels what is being copied, keeps what was there and deletes nothing', () async {
    for (var i = 0; i < 6; i++) {
      writeRandom(lab.l('big$i'), 40 << 20);
    }
    there('big0', 'old');
    there('extra', 'e');
    final plan = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    final running = it.run(plan, selected: {...plan.copies, ...plan.deletions});
    await waitFor(() => lab.queue.tasks.any((t) => t.transferredBytes > 0));
    expect(it.syncs.isRunning, isTrue);
    await expectLater(it.run(plan), throwsA(anything), reason: 'one at a time');
    it.syncs.stop();
    final done = await running;
    expect((done.stopped, done.deleted, done.failed), (true, 0, 0));
    expect(done.copied, lessThan(6));
    expect(lab.queue.tasks.where((t) => !t.isFinished), isEmpty);
    expect(File(lab.r('extra')).existsSync(), isTrue);
    if (done.copied == 0) expect(File(lab.r('big0')).readAsStringSync(), 'old');
    await waitFor(() => lab.remotePartials.isEmpty);
  });

  test('a lost connection ends it with one report, and nothing is deleted', () async {
    for (var i = 0; i < 20; i++) {
      here('dir$i/a', 'a');
    }
    there('extra', 'e');
    final plan = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    lab.relay
      ..refuse = true
      ..cut();
    final done = await it.run(plan);
    expect((done.failed, done.deleted), (1, 0));
    expect(done.notDeleted, isNotNull);
    expect(File(lab.r('extra')).existsSync(), isTrue);
  });

  test('a connection lost while files are copied ends it, says what is left and deletes nothing', () async {
    for (var i = 0; i < 6; i++) {
      writeRandom(lab.l('big$i'), 40 << 20);
    }
    there('big0', 'old');
    there('extra', 'e');
    final plan = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    final running = it.run(plan, selected: {...plan.copies, ...plan.deletions});
    await waitFor(() => lab.queue.tasks.any((t) => t.transferredBytes > 0));
    lab.relay
      ..refuse = true
      ..cut();
    final done = await running.timeout(const Duration(seconds: 20));
    expect(it.syncs.isRunning, isFalse);
    expect((done.failed, done.deleted, done.stopped), (1, 0, false));
    expect(done.notDeleted, isNotNull);
    expect(done.done, done.copied + 1, reason: 'the other copies that were under way are not over');
    expect(File(lab.r('extra')).existsSync(), isTrue);
    expect(File(lab.r('big0')).readAsStringSync(), 'old');
    // They are ordinary transfers, and go on once the server is back.
    final waiting = lab.queue.tasks.where((t) => !t.isFinished).toList();
    expect(waiting, isNotEmpty);
    lab.relay.refuse = false;
    for (final t in waiting) {
      await expectCompleted(t);
    }
    expect(sha(lab.r('big0')), sha(lab.l('big0')));
  });

  test('a stop before the deletions is recorded as one, not as a failure', () async {
    writeRandom(lab.l('big'), 40 << 20);
    there('extra', 'e');
    final plan = it.plan(await it.compare(), SyncDirection.upload, mirror: true);
    final running = it.run(plan);
    await waitFor(() => lab.queue.tasks.any((t) => t.transferredBytes > 0));
    it.syncs.stop();
    expect((await running).notDeleted, contains('stopped'));
    final log = lab.app.container.read(activityRepositoryProvider);
    ActivityEvent? event;
    for (var i = 0; i < 100 && event == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      event = (await log.query(const ActivityFilter())).where((e) => e.action == 'sync').firstOrNull;
    }
    expect(event?.outcome, ActivityOutcome.cancelled);
  });

  test('a server without a checksum tool is not asked for each file, and nothing is claimed', () async {
    final bare = await TestSshd.start(extraConfig: ['SetEnv PATH=/nonexistent']);
    addTearDown(bare.dispose);
    final other = await TransferLab.start(bare);
    addTearDown(other.dispose);
    for (var i = 0; i < 40; i++) {
      _write(other.l('f$i'), 'a');
      _write(other.r('f$i'), 'b');
    }
    final pair = await _Pair.open(other);
    var asked = 0;
    final checked = await compareContents(
      await pair.compare(),
      connection: pair.connection,
      mayRunCommands: true,
      cancellation: SizeCancellation(),
      onProgress: (done, _) => asked = done,
    );
    expect(checked!.differences, isEmpty);
    expect((checked.content!.same, checked.content!.different, checked.content!.unavailable), (0, 0, 40));
    expect(checked.content!.reason, contains('could not compute'));
    expect(asked, lessThan(10));
  });

  group('a transfer that expects something at its destination', () {
    TransferTask copy(TransferDirection direction, TransferExpectation expected) => lab.queue.enqueue(
      direction: direction,
      localPath: lab.l('f'),
      remotePath: lab.r('f'),
      isDirectory: false,
      connection: it.connection,
      options: TransferOptions(destination: expected),
    );
    for (final direction in TransferDirection.values) {
      final up = direction == TransferDirection.upload;
      test('looks again right before it puts the file in place (${direction.name})', () async {
        writeRandom(up ? lab.l('f') : lab.r('f'), 24 << 20);
        final target = up ? lab.r('f') : lab.l('f');
        _write(target, 'old');
        final then = TransferExpectation.file(size: 3, modified: _noon.millisecondsSinceEpoch ~/ 1000);
        final task = copy(direction, then);
        await waitFor(() => task.transferredBytes > 0);
        _write(target, 'new', 5);
        await waitFor(() => task.isFinished);
        expect(task.failure?.kind, TransferFailureKind.destinationChanged, reason: '${task.error}');
        expect(File(target).readAsStringSync(), 'new');
        expect([...lab.localPartials, ...lab.remotePartials], isEmpty);

        // Trying again changes nothing, as it is still not what was agreed.
        lab.queue.retry(task);
        await waitFor(() => task.isFinished);
        expect(File(target).readAsStringSync(), 'new');
        _write(target, 'old');
        lab.queue.retry(task);
        await expectCompleted(task);
        expect(sha(lab.l('f')), sha(lab.r('f')));
      });
    }
  });
}
