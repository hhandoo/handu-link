import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart' show SftpClient;
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/folder_sync.dart';
import 'package:handu_link/features/sftp/folder_walk.dart';
import 'package:handu_link/features/sftp/remote_fs.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/sftp/ui/file_pane.dart';
import 'package:handu_link/features/sftp/ui/folder_compare_dialog.dart';
import 'package:handu_link/features/sftp/ui/sftp_page.dart';
import 'package:handu_link/features/sftp/ui/text_diff_dialog.dart';
import 'package:handu_link/features/ssh/ssh_connection.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';
import 'package:handu_link/shared/dialogs/app_dialogs.dart';
import 'package:handu_link/shared/widgets/common.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../support/app_harness.dart';
import '../support/fonts.dart';
import '../support/test_env.dart';

/// Comparing and synchronising from the file browser, with a second folder
/// of this computer behind the server's side.
void main() {
  setUpAll(loadAppFonts);

  late Directory here;
  late Directory there;
  late _Queue queue;
  final noon = DateTime(2024, 5, 6, 12);

  setUp(() {
    here = Directory.systemTemp.createTempSync('cmp-here-');
    there = Directory.systemTemp.createTempSync('cmp-there-');
    queue = _Queue();
  });
  tearDown(() {
    here.deleteSync(recursive: true);
    there.deleteSync(recursive: true);
  });

  void write(Directory dir, String name, String text, [int seconds = 0]) => File('${dir.path}/$name')
    ..writeAsStringSync(text)
    ..setLastModifiedSync(noon.add(Duration(seconds: seconds)));
  String? read(Directory dir, String name) {
    final f = File('${dir.path}/$name');
    return f.existsSync() ? f.readAsStringSync() : null;
  }

  void testApp(String name, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(name, body, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  Future<void> work(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
    await settle(tester);
  }

  bool shown(Object text) => (text is Pattern ? find.textContaining(text) : find.text('$text')).evaluate().isNotEmpty;

  Future<TestEnv> open(WidgetTester tester, {Size size = const Size(1360, 860)}) async {
    final server = SftpProfile(
      id: 's',
      name: 'Files',
      host: 'files.example.com',
      username: 'u',
      localPath: here.path,
      createdAt: at,
      updatedAt: at,
    );
    final env = await pumpApp(
      tester,
      size: size,
      location: '/sftp',
      overrides: [
        transferQueueProvider.overrideWith((ref) => queue),
        sftpSessionProvider.overrideWith(
          () => SftpSessionController(
            SftpSessionState(
              serverId: 's',
              server: server,
              label: 'Files',
              connection: _Connection(),
              source: _Server(there.path),
            ),
          ),
        ),
      ],
    );
    await work(
      tester,
      () => tester
          .stateList<FilePaneState>(find.byType(FilePane, skipOffstage: false))
          .every((p) => p.currentDir != null),
    );
    return env;
  }

  final compareButton = find.byWidgetPredicate((w) => w is IconAction && w.tooltip == 'Compare folders');
  Finder inDialog(Finder f) => find.descendant(of: find.byType(AppDialog), matching: f);

  Future<void> tap(WidgetTester tester, String text) async {
    final button = inDialog(find.text(text)).last;
    await tester.ensureVisible(button);
    await tester.pump();
    await tester.tap(button);
    await settle(tester);
  }

  testApp('compares, shows the plan before anything happens, and synchronises', (tester) async {
    write(here, 'new', 'new here');
    write(here, 'edited', 'line one\nmine\n', 60);
    write(there, 'edited', 'line one\ntheirs\n');
    write(there, 'extra', 'extra');
    write(here, 'same', 's');
    write(there, 'same', 's');
    final env = await open(tester);
    await tester.tap(compareButton);
    await work(tester, () => shown('3 differences, 1 file the same.'));
    expect(shown('Only here 1') && shown('Only on server 1') && shown('Newer here 1'), isTrue);

    // One kind only; the others stay selected behind it.
    await tap(tester, 'Only here 1');
    expect(inDialog(find.text('new')), findsOneWidget);
    expect(inDialog(find.text('extra')), findsNothing);
    expect(shown('3 selected'), isTrue);
    await tap(tester, 'All 3');

    await tap(tester, 'Show plan');
    expect(shown('Nothing has been changed yet.'), isTrue);
    expect(shown('2 uploads, 1 file replaced, ${17 + 8 - 3} B to copy'), isTrue);
    expect(inDialog(find.text('extra')), findsNothing, reason: 'deleting is off');
    expect(queue.enqueued, isEmpty);

    await tap(tester, 'Synchronise');
    await work(tester, () => shown('Synchronised: 2 files copied.'));
    expect((read(there, 'new'), read(there, 'edited')), ('new here', 'line one\nmine\n'));
    expect(read(there, 'extra'), 'extra');
    final options = queue.enqueued.map((t) => t.options);
    expect(options.every((o) => o.conflict == TransferConflictPolicy.overwrite && o.preserveTimestamps), isTrue);
    expect(options.every((o) => o.destination != null), isTrue);

    await tap(tester, 'Compare again');
    await work(tester, () => shown('1 difference, 3 files the same.'));
    await tap(tester, 'Close');
    expect(find.byType(AppDialog), findsNothing);
    await finish(tester, env);
  });

  testApp('deleting has to be switched on, and confirmed with the number', (tester) async {
    write(there, 'one', '1');
    write(there, 'two', '2');
    write(there, 'three', '3');
    final env = await open(tester);
    await tester.tap(compareButton);
    await work(tester, () => shown('3 differences, 0 files the same.'));
    await tap(tester, 'Show plan');
    expect(shown('Nothing to do'), isTrue);
    await tap(tester, 'Also delete what is only on the server');
    expect(shown('Delete on the server'), isTrue);
    expect(shown('3 items deleted (3 B)'), isTrue);
    await tap(tester, 'two');
    expect(shown('2 items deleted (2 B)'), isTrue);

    await tap(tester, 'Synchronise…');
    expect(shown('Delete 2 items on the server?'), isTrue);
    await tap(tester, 'Cancel');
    expect(there.listSync(), hasLength(3));

    await tap(tester, 'Synchronise…');
    await tap(tester, 'Synchronise and delete 2');
    await work(tester, () => shown('Synchronised: 0 files copied, 2 items deleted.'));
    expect((read(there, 'one'), read(there, 'two'), read(there, 'three')), (null, '2', null));

    // Off again in the next plan.
    await tap(tester, 'Compare again');
    await work(tester, () => shown('1 difference, 0 files the same.'));
    await tap(tester, 'Show plan');
    expect(shown('Nothing to do'), isTrue);
    await finish(tester, env);
  });

  testApp('a newer file is pointed out and stays unticked; what went wrong is listed', (tester) async {
    write(here, 'a', 'mine');
    write(there, 'a', 'newer', 60);
    final env = await open(tester);
    await tester.tap(compareButton);
    await work(tester, () => shown('1 difference, 0 files the same.'));
    await tap(tester, 'Show plan');
    expect(shown('1 file on the server is newer.'), isTrue);
    expect(shown('Nothing to do'), isTrue);
    await tap(tester, 'a');
    expect(shown(RegExp('^1 upload, 1 file replaced')), isTrue);
    write(there, 'a', 'changed by someone', 90);
    queue.check = true;
    await tap(tester, 'Synchronise');
    await work(tester, () => shown('Synchronised: 0 files copied, 1 failed.'));
    expect(shown('It is not what was agreed.'), isTrue);
    expect(read(there, 'a'), 'changed by someone');
    await finish(tester, env);
  });

  test('the summary does not claim more than was done', () {
    String summary({required int done, int copied = 0, int failed = 0, bool stopped = false}) => syncSummary(
      SyncProgress(
        localRoot: '/a',
        remoteRoot: '/b',
        total: 9,
        done: done,
        copied: copied,
        deleted: 0,
        failures: const [],
        failed: failed,
        stopping: stopped,
        running: false,
        deleting: false,
      ),
    );
    expect(summary(done: 9, copied: 9), 'Synchronised: 9 files copied.');
    // The connection was lost.
    expect(summary(done: 3, copied: 2, failed: 1), startsWith('Not everything was synchronised: '));
    expect(summary(done: 3, copied: 2, failed: 1), endsWith(' 1 failed, 6 not done.'));
    expect(summary(done: 2, copied: 2, stopped: true), 'Synchronising was stopped: 2 files copied, 7 not done.');
  });

  testApp('rows can be ticked with assistive technology, and say whether they are', (tester) async {
    final semantics = tester.ensureSemantics();
    write(here, 'a', 'x');
    final env = await open(tester);
    await tester.tap(compareButton);
    await work(tester, () => shown('1 difference, 0 files the same.'));
    final row = find.semantics.byLabel(RegExp(r'^a\. Only here\.'));
    expect(row, findsOne);
    expect(row.evaluate().single, isSemantics(isChecked: true, hasTapAction: true));
    tester.semantics.performAction(row, SemanticsAction.tap);
    await settle(tester);
    expect(row.evaluate().single, isSemantics(isChecked: false));
    expect(shown('0 selected'), isTrue);
    semantics.dispose();
    await finish(tester, env);
  });

  testApp('two files are compared line by line, with marks as well as colours', (tester) async {
    final semantics = tester.ensureSemantics();
    final lines = [for (var i = 0; i < 40; i++) 'line $i'];
    write(here, 'conf', [...lines, 'mine'].join('\n'), 60);
    write(there, 'conf', [...lines, 'theirs', 'more'].join('\n'));
    final env = await open(tester);
    await tester.tap(compareButton);
    await work(tester, () => shown('1 difference, 0 files the same.'));
    await tester.tap(find.byWidgetPredicate((w) => w is IconAction && w.tooltip.startsWith('Show the differences')));
    await work(tester, () => shown('1 line only here, 2 lines only on the server.'));
    final diff = find.byType(TextDiffDialog);
    Finder inDiff(String text) => find.descendant(of: diff, matching: find.text(text));
    expect((inDiff('-').evaluate().length, inDiff('+').evaluate().length), (1, 2));
    expect(inDiff('37 equal lines not shown'), findsOneWidget);
    expect(find.semantics.byLabel('Only here, line 41: mine'), findsOne);
    expect(find.semantics.byLabel('Only on the server, line 42: more'), findsOne);
    await tester.tap(inDiff('Show only the changes'));
    await settle(tester);
    expect(inDiff('line 0'), findsOneWidget);
    semantics.dispose();
    await finish(tester, env);
  });

  testApp('a file is compared from its menu with the one of the same name', (tester) async {
    write(here, 'conf', 'a\n');
    write(there, 'conf', 'b\n');
    write(here, 'alone', 'a\n');
    final env = await open(tester);
    final local = find.byWidgetPredicate((w) => w is FilePane && w.title == 'Local');
    Future<void> compare(String name) async {
      await tester.tap(
        find.descendant(of: local, matching: find.text(name)),
        buttons: kSecondaryMouseButton,
      );
      await settle(tester);
      await tester.tap(find.text('Compare with the server…'));
      await settle(tester);
    }

    await compare('conf');
    await work(tester, () => shown('1 line only here, 1 line only on the server.'));
    await tap(tester, 'Close');
    await compare('alone');
    await work(tester, () => shown(RegExp('There is no "alone" in the folder on the server')));
    expect(find.byType(TextDiffDialog), findsNothing);
    await finish(tester, env);
  });

  testApp('something that is not text is said to be so', (tester) async {
    File('${here.path}/bin').writeAsBytesSync([1, 0, 2]);
    File('${there.path}/bin').writeAsBytesSync([1, 0, 2, 3]);
    final env = await open(tester);
    await tester.tap(compareButton);
    await work(tester, () => shown('1 difference, 0 files the same.'));
    await tester.tap(find.byWidgetPredicate((w) => w is IconAction && w.tooltip.startsWith('Show the differences')));
    await work(tester, () => shown(RegExp('is not UTF-8 text')));
    await finish(tester, env);
  });

  testApp('leaving the page does not stop it, and the outcome is told', (tester) async {
    write(here, 'a', 'x');
    queue.hold = true;
    final env = await open(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(SftpPage)));
    await tester.tap(compareButton);
    await work(tester, () => shown('1 difference, 0 files the same.'));
    await tap(tester, 'Show plan');
    await tap(tester, 'Synchronise');
    await work(tester, () => queue.enqueued.isNotEmpty);
    expect(shown('Copying: 0 of 1 done'), isTrue);
    await tap(tester, 'Close');
    expect(container.read(folderSyncProvider)!.running, isTrue);

    // Asked for again, it shows the one under way.
    await tester.tap(compareButton);
    await settle(tester);
    expect(shown('Copying: 0 of 1 done'), isTrue);
    await tap(tester, 'Close');
    queue.finishAll();
    await work(tester, () => shown('Synchronised: 1 file copied.'));
    expect(read(there, 'a'), 'x');
    await finish(tester, env);
  });

  testApp('everything fits on a phone', (tester) async {
    for (var i = 0; i < 12; i++) {
      write(i.isEven ? here : there, 'a rather long file name to be compared, number $i.txt', 'x' * 3000);
    }
    write(here, 'conf', 'mine ${'long ' * 60}', 60);
    write(there, 'conf', 'theirs');
    final env = await open(tester, size: const Size(360, 720));
    expectNoOverflow(tester);
    await tester.tap(compareButton);
    await work(tester, () => shown('13 differences, 0 files the same.'));
    expectNoOverflow(tester, reason: 'differences');
    await tap(tester, 'Newer here 1');
    await tester.tap(find.byWidgetPredicate((w) => w is IconAction && w.tooltip.startsWith('Show the differences')));
    await work(tester, () => shown('1 line only here, 1 line only on the server.'));
    expectNoOverflow(tester, reason: 'text');
    await tap(tester, 'Close');
    await tap(tester, 'Show plan');
    await tap(tester, 'Also delete what is only on the server');
    expectNoOverflow(tester, reason: 'plan');
    expect(find.byType(FolderCompareDialog), findsOneWidget);
    await finish(tester, env);
  });
}

class _Connection implements SshConnection {
  @override
  bool get isConnected => true;
  @override
  void retain() {}
  @override
  Future<void> release() async {}
  @override
  Future<AppException?> get closed => Completer<AppException?>().future;
  @override
  SshTarget get target => const SshTarget(label: 'Files', host: 'files.example.com', port: 22, username: 'u');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client implements SftpClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A folder of this computer as the server's.
class _Server extends RemoteFileSource {
  _Server(this.dir) : super(RemoteFs(_Client()));
  final String dir;
  static const _files = LocalFileSource();

  @override
  SizeWalkSource get sizeWalker => _files.sizeWalker;
  @override
  Future<String> home() async => dir;
  @override
  Future<List<FileEntry>> list(String dir) => _files.list(dir);
  @override
  Future<bool> exists(String path) => _files.exists(path);
  @override
  Future<FileEntry> stat(String path, {bool followLinks = true}) => _files.stat(path, followLinks: followLinks);
  @override
  Future<Uint8List> read(String path, {int? limit, SizeCancellation? cancel}) =>
      _files.read(path, limit: limit ?? 1 << 30);
  @override
  Future<void> delete(FileEntry entry) => _files.delete(entry);
}

/// Copies between the two folders at once, or when told to.
class _Queue extends TransferQueue {
  final enqueued = <TransferTask>[];
  bool hold = false;

  /// Refuse as the real one does when the destination is not as agreed.
  bool check = false;

  @override
  TransferTask enqueue({
    required TransferDirection direction,
    required String localPath,
    required String remotePath,
    required bool isDirectory,
    required SshConnection connection,
    bool? preserveTimestamps,
    TransferConflictPolicy? conflict,
    TransferPriority priority = TransferPriority.normal,
    TransferOptions? options,
    bool join = true,
  }) {
    final task = TransferTask(
      id: remotePath,
      direction: direction,
      localPath: localPath,
      remotePath: remotePath,
      isDirectory: isDirectory,
      connection: connection,
      options: options ?? const TransferOptions(),
    );
    enqueued.add(task);
    if (!hold) _finish(task);
    return task;
  }

  void finishAll() => enqueued.forEach(_finish);

  void _finish(TransferTask t) {
    if (check) {
      t
        ..error = 'It is not what was agreed.'
        ..status = TransferStatus.failed;
      return;
    }
    final (from, to) = t.direction == TransferDirection.upload
        ? (t.localPath, t.remotePath)
        : (t.remotePath, t.localPath);
    File(to)
      ..writeAsBytesSync(File(from).readAsBytesSync())
      ..setLastModifiedSync(File(from).lastModifiedSync());
    t
      ..status = TransferStatus.completed
      ..markDone();
  }
}
