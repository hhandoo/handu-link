import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart' show SftpClient;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/remote_fs.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/sftp/ui/file_pane.dart';
import 'package:handu_link/features/sftp/ui/sftp_page.dart';
import 'package:handu_link/features/ssh/ssh_connection.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';
import 'package:handu_link/shared/dialogs/app_dialogs.dart';
import 'package:handu_link/shared/widgets/common.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:path/path.dart' as p;

import '../support/app_harness.dart';
import '../support/fonts.dart';

void main() {
  setUpAll(loadAppFonts);

  void testApp(String name, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(name, body, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  Future<void> settleFiles(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  SftpProfile server(String localPath) => SftpProfile(
    id: 's',
    name: 'Files',
    host: 'files.example.com',
    username: 'u',
    localPath: localPath,
    createdAt: at,
    updatedAt: at,
  );

  LocalFileSource localSource(WidgetTester tester) =>
      tester.widget<FilePane>(find.byWidgetPredicate((w) => w is FilePane && w.title == 'Local')).source!
          as LocalFileSource;

  testApp('a network path as the local start folder is not opened', (tester) async {
    final env = await pumpApp(
      tester,
      location: '/sftp',
      overrides: [
        sftpSessionProvider.overrideWith(
          () => SftpSessionController(
            SftpSessionState(serverId: 's', server: server(r'\\attacker\share'), label: 'Files'),
          ),
        ),
      ],
    );
    await settleFiles(tester);
    expect(localSource(tester).startPath, isEmpty, reason: 'the home folder is shown instead');
    expect(find.text('The local start folder is a network path, so the home folder is shown.'), findsOneWidget);
    await finish(tester, env);
  });

  testApp('the local start folder opens and stays put when the page rebuilds', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sftp-local-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/marker.txt').writeAsStringSync('x');
    final env = await pumpApp(
      tester,
      location: '/sftp',
      overrides: [
        sftpSessionProvider.overrideWith(
          () => SftpSessionController(SftpSessionState(serverId: 's', server: server(dir.path), label: 'Files')),
        ),
      ],
    );
    await settleFiles(tester);
    final source = localSource(tester);
    expect(source.startPath, dir.path);
    expect(find.text('marker.txt'), findsOneWidget);

    // The session changes (as on disconnecting) but the server stays: the
    // local side is the same source, so the pane keeps its folder.
    final container = ProviderScope.containerOf(tester.element(find.byType(SftpPage)));
    await container.read(sftpSessionProvider.notifier).disconnect();
    await settleFiles(tester);
    expect(identical(localSource(tester), source), isTrue);
    await finish(tester, env);
  });

  testApp('going to another page and back opens each pane where it was left', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sftp-visit-');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/start.txt').writeAsStringSync('x');
    Directory('${dir.path}/logs').createSync();
    File('${dir.path}/logs/today.log').writeAsStringSync('x');
    Directory('${dir.path}/old').createSync();
    final env = await pumpApp(
      tester,
      location: '/sftp',
      overrides: [
        sftpSessionProvider.overrideWith(
          () => SftpSessionController(SftpSessionState(serverId: 's', server: server(dir.path), label: 'Files')),
        ),
      ],
    );
    await settleFiles(tester);
    expect(find.text('start.txt'), findsOneWidget);
    FilePaneState local() =>
        tester.state<FilePaneState>(find.byWidgetPredicate((w) => w is FilePane && w.title == 'Local'));
    Future<void> openFolder(String path) async {
      await tester.tap(
        find.descendant(
          of: find.byWidgetPredicate((w) => w is FilePane && w.title == 'Local'),
          matching: find.byIcon(LucideIcons.pencilLine),
        ),
      );
      await tester.pump();
      final field = find.descendant(
        of: find.byWidgetPredicate((w) => w is FilePane && w.title == 'Local'),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, path);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await settleFiles(tester);
    }

    await openFolder('${dir.path}/logs');
    expect(find.text('today.log'), findsOneWidget);
    rootNavigatorKey.currentContext!.go('/settings');
    await settle(tester);
    expect(find.byType(FilePane), findsNothing);

    // Back: the folder and its listing are there in the first frame.
    rootNavigatorKey.currentContext!.go('/sftp');
    await tester.pump();
    expect(local().currentDir, p.join(dir.path, 'logs'));
    expect(find.text('today.log'), findsOneWidget);
    expect(find.byType(LoadingState), findsNothing);
    await settleFiles(tester);
    expect(find.text('today.log'), findsOneWidget);

    // Home still goes to the start folder.
    await tester.tap(
      find.descendant(
        of: find.byWidgetPredicate((w) => w is FilePane && w.title == 'Local'),
        matching: find.byIcon(LucideIcons.house),
      ),
    );
    await settleFiles(tester);
    expect(local().currentDir, dir.path);

    // A folder that is gone by the next visit: the start folder instead.
    await openFolder('${dir.path}/old');
    rootNavigatorKey.currentContext!.go('/settings');
    await settle(tester);
    Directory('${dir.path}/old').deleteSync();
    rootNavigatorKey.currentContext!.go('/sftp');
    await settleFiles(tester);
    expect(local().currentDir, dir.path);
    expect(find.text('start.txt'), findsOneWidget);
    expect(find.byType(ErrorPanel), findsNothing);
    await finish(tester, env);
  });

  testApp('finished transfers refresh only the side they changed, a few times a second at most', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sftp-refresh-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final queue = _ReportingQueue();
    final env = await pumpApp(
      tester,
      location: '/sftp',
      overrides: [
        sftpSessionProvider.overrideWith(
          () => SftpSessionController(SftpSessionState(serverId: 's', server: server(dir.path), label: 'Files')),
        ),
        transferQueueProvider.overrideWith((ref) => queue),
      ],
    );
    await settleFiles(tester);
    int token(String title) =>
        tester.widget<FilePane>(find.byWidgetPredicate((w) => w is FilePane && w.title == title)).refreshToken;
    final local0 = token('Local'), remote0 = token('Remote');

    // A folder of small files comes down: 40 downloads in 0.4 s, more still running.
    queue.running = 3;
    for (var i = 0; i < 40; i++) {
      queue.finish(TransferDirection.download);
      await tester.pump(const Duration(milliseconds: 10));
    }
    await tester.pump(SftpPage.refreshEvery);
    expect(token('Local') - local0, inInclusiveRange(1, 2), reason: 'read again a few times, not 40');
    expect(token('Remote'), remote0, reason: 'a download changes nothing on the server');

    // The last one ends: the local side is read at once.
    final local1 = token('Local');
    queue.running = 0;
    queue.finish(TransferDirection.download);
    await tester.pump();
    expect(token('Local'), local1 + 1);

    // An upload changes the server's side only.
    queue.finish(TransferDirection.upload);
    await tester.pump();
    expect(token('Remote'), remote0 + 1);
    expect(token('Local'), local1 + 1);

    // Progress alone reads nothing again.
    queue.running = 1;
    for (var i = 0; i < 10; i++) {
      queue.progress();
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(token('Remote'), remote0 + 1);
    expect(token('Local'), local1 + 1);
    await finish(tester, env);
  });

  testApp('opening the server chosen last connects again when it is disconnected', (tester) async {
    final session = _Session(SftpSessionState(serverId: 's', server: server(''), label: 'Files'));
    final env = await pumpApp(
      tester,
      location: '/connections',
      overrides: [sftpSessionProvider.overrideWith(() => session)],
    );
    rootNavigatorKey.currentContext!.go('/sftp?server=s');
    await settleFiles(tester);
    expect(session.opened, ['sftp:s']);

    // From the page itself, to another one.
    rootNavigatorKey.currentContext!.go('/sftp?server=other');
    await settleFiles(tester);
    expect(session.opened, ['sftp:s', 'sftp:other']);

    session.connecting('t');
    await settleFiles(tester);
    expect(find.text('Connecting…'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settleFiles(tester);
    expect(find.text('Connecting…'), findsNothing);
    expect(find.text('Reconnect'), findsOneWidget);
    expect(find.text('Reconnect above, or choose another server.'), findsOneWidget);
    await finish(tester, env);
  });

  testApp('a connection lost while another page is open is told on coming back', (tester) async {
    final session = _Session(SftpSessionState(serverId: 's', server: server(''), label: 'Files'));
    final env = await pumpApp(
      tester,
      location: '/connections',
      overrides: [sftpSessionProvider.overrideWith(() => session)],
    );
    session.failure = (
      error: AppException(FailureKind.disconnected, 'The server went away.'),
      title: 'SFTP disconnected',
      lost: 'u@files.example.com',
    );
    await settleFiles(tester);
    expect(find.textContaining('SFTP disconnected'), findsNothing);
    rootNavigatorKey.currentContext!.go('/sftp');
    await settleFiles(tester);
    expect(find.text('SFTP disconnected: The server went away.'), findsOneWidget);
    await finish(tester, env);
  });

  testApp('with nothing saved, the page says how to get a server', (tester) async {
    final env = await pumpApp(tester, location: '/sftp');
    await settleFiles(tester);
    expect(find.textContaining('Choose a server above'), findsNothing);
    expect(find.text('Add an SFTP connection above, or choose Browse files on an SSH connection.'), findsOneWidget);
    await finish(tester, env);
  });

  testApp('the size of a selection counts files, and never calls a folder empty', (tester) async {
    final dir = Directory.systemTemp.createTempSync('sftp-size-');
    addTearDown(() => dir.deleteSync(recursive: true));
    Directory('${dir.path}/folder').createSync();
    File('${dir.path}/a.bin').writeAsBytesSync(List.filled(2048, 0));
    final env = await pumpApp(
      tester,
      location: '/sftp',
      overrides: [
        sftpSessionProvider.overrideWith(
          () => SftpSessionController(SftpSessionState(serverId: 's', server: server(dir.path), label: 'Files')),
        ),
      ],
    );
    await settleFiles(tester);
    await tester.tap(find.text('folder'));
    await tester.pump();
    expect(find.text('1 selected'), findsOneWidget, reason: 'at once, without waiting for a second click');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.tap(find.text('a.bin'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await settleFiles(tester);
    expect(find.text('2 selected, 2.0 KB in files'), findsOneWidget);

    // The second of two clicks opens, however close they are.
    await tester.tap(find.text('folder'));
    await tester.tap(find.text('folder'));
    await settleFiles(tester);
    expect(find.text('a.bin'), findsNothing);
    expect(find.text('Empty folder'), findsOneWidget);
    await finish(tester, env);
  });

  testApp('an upload chosen just before leaving the page still starts, and a failing one says why', (tester) async {
    final remote = _Remote();
    final queue = _ReportingQueue();
    final env = await pumpApp(
      tester,
      location: '/sftp',
      overrides: [
        sftpSessionProvider.overrideWith(
          () => SftpSessionController(
            SftpSessionState(
              serverId: 's',
              server: server(''),
              label: 'Files',
              connection: _Connection(),
              source: remote,
            ),
          ),
        ),
        transferQueueProvider.overrideWith((ref) => queue),
      ],
    );
    await settleFiles(tester);
    const file = FileEntry(name: 'a.txt', path: '/tmp/a.txt', isDirectory: false);
    Future<void> upload() =>
        tester.widget<FilePane>(find.byWidgetPredicate((w) => w is FilePane && w.title == 'Local')).onTransfer([file]);

    remote.answer = Completer()..completeError(AppException(FailureKind.sftp, 'Permission denied.'));
    await upload();
    await settleFiles(tester);
    expect(find.text('Could not start the transfer: Permission denied.'), findsOneWidget);
    expect(queue.enqueued, isEmpty);

    remote.answer = Completer();
    final uploading = upload();
    rootNavigatorKey.currentContext!.go('/settings');
    await settle(tester);
    expect(find.byType(SftpPage), findsNothing);
    remote.answer.complete(false);
    await uploading;
    expect(queue.enqueued, ['/srv/a.txt']);
    await finish(tester, env);
  });

  testApp('files dropped on a folder go to that folder, whatever is open', (tester) async {
    final remote = _Remote()..answer = (Completer()..complete(false));
    final queue = _ReportingQueue();
    final env = await pumpApp(
      tester,
      location: '/sftp',
      overrides: [
        sftpSessionProvider.overrideWith(
          () => SftpSessionController(
            SftpSessionState(
              serverId: 's',
              server: server(''),
              label: 'Files',
              connection: _Connection(),
              source: remote,
            ),
          ),
        ),
        transferQueueProvider.overrideWith((ref) => queue),
      ],
    );
    await settleFiles(tester);
    final dir = Directory.systemTemp.createTempSync('drop-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/a.txt')..writeAsStringSync('x');
    final pane = find.byWidgetPredicate((w) => w is FilePane && w.title == 'Remote');
    expect(tester.state<FilePaneState>(pane).currentDir, '/srv');
    unawaited(tester.widget<FilePane>(pane).onOsDrop!([file.path], '/srv/inner'));
    for (var i = 0; i < 100 && queue.enqueued.isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(queue.enqueued, ['/srv/inner/a.txt']);
    await finish(tester, env);
  });

  testApp('the SFTP editor refuses a network path as the local start folder', (tester) async {
    final env = await pumpApp(tester, location: '/sftp/servers');
    Finder inDialog(Finder f) => find.descendant(of: find.byType(AppDialog), matching: f);
    await tester.tap(find.text('New SFTP connection').first);
    await settle(tester);
    final host = find.ancestor(of: find.text('files.example.com or 10.0.0.5'), matching: find.byType(TextField));
    await tester.enterText(host, 'nas.example.com');
    final local = find.ancestor(of: find.text('Home folder'), matching: find.byType(TextField));
    await tester.enterText(local, r'\\attacker\share');
    await settle(tester);
    await tester.tap(inDialog(find.text('Save')));
    await settle(tester);
    expect(find.byType(AppDialog), findsOneWidget);
    expect(find.text('Use a folder on this computer, not a network path.'), findsOneWidget);
    expect(await tester.runAsync(env.sftpProfiles.getAll), isEmpty);

    await tester.enterText(local, '/srv/files');
    // Another user's home folder is a shell's shorthand; SFTP knows none.
    final remote = find.ancestor(of: find.text('Login folder'), matching: find.byType(TextField));
    await tester.enterText(remote, '~bob');
    await settle(tester);
    await tester.tap(inDialog(find.text('Save')));
    await settle(tester);
    expect(find.text('Use an absolute path such as /var/www or ~/www, or leave empty.'), findsOneWidget);
    await tester.enterText(remote, '~/www');
    await settle(tester);
    await tester.tap(inDialog(find.text('Save')));
    await settle(tester);
    expect(find.byType(AppDialog), findsNothing);
    expect((await tester.runAsync(env.sftpProfiles.getAll))!.single.localPath, '/srv/files');
    await finish(tester, env);
  });
}

/// Notes what the page asks to open, without connecting.
class _Session extends SftpSessionController {
  _Session(super.initial);
  final opened = <String>[];
  SftpFailure? failure;

  @override
  Future<void> open(String choice) async {
    opened.add(choice);
    state = SftpSessionState(serverId: choice.substring(5));
  }

  void connecting(String id) => state = SftpSessionState(serverId: id, connecting: true);

  @override
  SftpFailure? takeFailure() {
    final f = failure;
    failure = null;
    return f;
  }
}

/// A connection that is up, and nothing more.
class _Connection implements SshConnection {
  @override
  bool get isConnected => true;
  @override
  SshTarget get target => const SshTarget(label: 'Files', host: 'files.example.com', port: 22, username: 'u');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client implements SftpClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An empty folder whose names are looked up when the test says so.
class _Remote extends RemoteFileSource {
  _Remote() : super(RemoteFs(_Client()));
  Completer<bool> answer = Completer();

  @override
  Future<String> home() async => '/srv';
  @override
  Future<List<FileEntry>> list(String dir) async => const [];
  @override
  Future<bool> exists(String path) => answer.future;
}

/// Reports finished transfers without moving any bytes.
class _ReportingQueue extends TransferQueue {
  int running = 0;
  int _uploads = 0;
  int _downloads = 0;
  final enqueued = <String>[];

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
    enqueued.add(remotePath);
    return TransferTask(
      id: remotePath,
      direction: direction,
      localPath: localPath,
      remotePath: remotePath,
      isDirectory: isDirectory,
      connection: connection,
    );
  }

  void finish(TransferDirection direction) {
    direction == TransferDirection.upload ? _uploads++ : _downloads++;
    notifyListeners();
  }

  void progress() => notifyListeners();

  @override
  int get activeCount => running;
  @override
  int get uploadsCompleted => _uploads;
  @override
  int get downloadsCompleted => _downloads;
}
