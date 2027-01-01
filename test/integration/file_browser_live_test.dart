@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/core/utilities/format.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/file_operations.dart';
import 'package:handu_link/features/sftp/file_preview.dart';
import 'package:handu_link/features/sftp/file_search.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/folder_walk.dart';
import 'package:handu_link/features/sftp/sftp_session.dart';
import 'package:handu_link/features/terminal/session_origin.dart';
import 'package:handu_link/features/terminal/workspace_controller.dart';
import 'package:path/path.dart' as p;

import '../support/test_env.dart';
import '../support/test_sshd.dart';

/// The file browser's session and operations against a real sshd, without
/// any page: what the panes call.
void main() {
  if (!TestSshd.available) {
    test('file browser', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }

  late TestSshd sshd;
  late _Relay relay;
  late TestEnv env;
  late ProviderContainer container;
  late Directory remote;
  final at = DateTime(2026);
  setUpAll(() async => sshd = await TestSshd.start());
  tearDownAll(() => sshd.dispose());

  String r(String name) => p.join(remote.path, name);
  int octal(String s) => int.parse(s, radix: 8);
  String modeOf(String name) => formatOctal(FileStat.statSync(r(name)).mode & 0xFFF);
  bool there(String name) => FileSystemEntity.typeSync(r(name), followLinks: false) != FileSystemEntityType.notFound;
  void write(String name, [String text = 'x']) => File(r(name))
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  Future<void> until(bool Function() check, String what) async {
    for (var i = 0; i < 400; i++) {
      if (check()) return;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    fail('Timed out waiting for $what');
  }

  SftpProfile server(String id, String keyId, {String? remotePath, int? port}) => SftpProfile(
    id: id,
    name: 'Files $id',
    host: '127.0.0.1',
    port: port ?? sshd.port,
    username: sshd.user,
    authMethod: AuthMethod.publicKey,
    keyId: keyId,
    remotePath: remotePath ?? remote.path,
    keepAliveSeconds: 0,
    createdAt: at,
    updatedAt: at,
  );

  setUp(() async {
    remote = Directory(Directory.systemTemp.createTempSync('browser-live-').resolveSymbolicLinksSync());
    relay = await _Relay.start(sshd.port);
    env = TestEnv();
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(env.db),
        secretStoreProvider.overrideWithValue(env.secrets),
        sshInteractionProvider.overrideWithValue(ScriptedInteraction()),
      ],
    );
    final pem = await sshd.createClientKey('browser_${DateTime.now().microsecondsSinceEpoch}');
    final keyId = (await env.vault.importKey(label: 'k', privatePem: pem)).id;
    for (final id in ['a', 'b']) {
      await env.sftpProfiles.upsert(server(id, keyId));
    }
    await env.sftpProfiles.upsert(server('relayed', keyId, port: relay.port));
    await env.sftpProfiles.upsert(server('gone', keyId, remotePath: r('no-such-folder')));
    await env.sftpProfiles.upsert(server('dead', keyId, port: 1));
    await env.connections.upsert(
      ConnectionProfile(
        id: 'ssh',
        name: 'Shell',
        host: '127.0.0.1',
        port: sshd.port,
        username: sshd.user,
        authMethod: AuthMethod.publicKey,
        keyId: keyId,
        createdAt: at,
        updatedAt: at,
      ),
    );
  });

  tearDown(() async {
    await container.read(sftpSessionProvider.notifier).disconnect();
    await container.read(connectionManagerProvider).dispose();
    container.dispose();
    await relay.close();
    await env.dispose();
    if (remote.existsSync()) remote.deleteSync(recursive: true);
  });

  SftpSessionController session() => container.read(sftpSessionProvider.notifier);
  SftpSessionState state() => container.read(sftpSessionProvider);
  int connections() => container.read(connectionManagerProvider).active.where((c) => c.isConnected).length;

  Future<FileSource> open([String choice = 'sftp:a']) async {
    await session().open(choice);
    expect(session().takeFailure(), isNull);
    return state().source!;
  }

  Future<FileEntry> entry(FileSource src, String name) async =>
      (await src.list(remote.path)).firstWhere((e) => e.name == name);

  Future<FileOperation> operate(
    FileOperationKind kind,
    FileSource src,
    List<FileEntry> entries,
    Future<bool> Function(FileEntry, OperationRun) step,
  ) async => (await container.read(fileOperationsProvider.notifier).run(kind, src, entries, step, where: 'test'))!;

  Future<FileOperation> delete(FileSource src, List<String> names) async => operate(FileOperationKind.delete, src, [
    for (final n in names) await entry(src, n),
  ], (e, run) => deleteTree(src, e, run));

  group('files', () {
    test('odd names are listed, renamed, moved and deleted as they are', () async {
      final src = await open();
      const odd = ['-rf', 'a b', "it's \$HOME;`id`", 'line\nbreak', 'grüße 日本', r'back\slash', '*?[x]', '~'];
      for (final n in odd) {
        await src.createFile(p.posix.join(remote.path, n));
      }
      expect([for (final e in await src.list(remote.path)) e.name], unorderedEquals(odd));
      await src.mkdir(r('to'));
      for (final n in odd) {
        await src.rename(r(n), r('to/$n 2'));
      }
      expect([for (final e in await src.list(r('to'))) e.name], unorderedEquals([for (final n in odd) '$n 2']));
      final op = await delete(src, ['to']);
      expect((op.done, op.failed), (1, 0));
      expect(remote.listSync(), isEmpty);
    });

    test('a new file and a rename never replace what is there, a dangling link included', () async {
      write('here.txt', 'kept');
      write('from.txt', 'moving');
      Link(r('dangling')).createSync('nowhere');
      final src = await open();
      for (final taken in ['here.txt', 'dangling']) {
        await expectLater(src.createFile(r(taken)), throwsA(isA<AppException>()), reason: taken);
        await expectLater(src.rename(r('from.txt'), r(taken)), throwsA(isA<AppException>()), reason: taken);
      }
      expect(File(r('here.txt')).readAsStringSync(), 'kept');
      expect(File(r('from.txt')).readAsStringSync(), 'moving');
      expect(Link(r('dangling')).targetSync(), 'nowhere');
      expect(there('nowhere'), isFalse, reason: 'nothing is created through the link');
      await src.createFile(r('new.txt'));
      expect(File(r('new.txt')).lengthSync(), 0);
    });

    test('links show where they point and whether that is there', () async {
      Directory(r('real')).createSync();
      Link(r('to-real')).createSync('real');
      Link(r('broken')).createSync('/no/such');
      final src = await open();
      final links = [
        for (final e in await src.list(remote.path))
          if (e.isSymlink) e,
      ];
      final by = {for (final e in await src.describeLinks(links)) e.name: e};
      expect((by['to-real']!.linkTarget, by['to-real']!.isBroken, by['to-real']!.isDirectory), ('real', false, true));
      expect((by['broken']!.linkTarget, by['broken']!.isBroken), ('/no/such', true));
    });

    test('deleting removes links, inside folders too, and never what they point to', () async {
      write('keep/precious.txt');
      write('doomed/sub/file.txt');
      Link(r('doomed/sub/to-keep')).createSync(r('keep'));
      Link(r('doomed/dangling')).createSync('nowhere');
      Link(r('link')).createSync(r('keep'));
      final src = await open();
      final op = await delete(src, ['link', 'doomed']);
      expect((op.total, op.done, op.failed), (2, 2, 0));
      expect(there('link') || there('doomed'), isFalse);
      expect(File(r('keep/precious.txt')).existsSync(), isTrue);
    });

    test('a folder replaced by a link since it was listed loses only the link', () async {
      write('keep/precious.txt');
      Directory(r('folder')).createSync();
      final src = await open();
      final listed = await entry(src, 'folder');
      Directory(r('folder')).deleteSync();
      Link(r('folder')).createSync(r('keep'));
      await operate(FileOperationKind.delete, src, [listed], (e, run) => deleteTree(src, e, run));
      expect(there('folder'), isFalse);
      expect(File(r('keep/precious.txt')).existsSync(), isTrue);
    });

    test('one item that fails is reported and the rest are still done', () async {
      write('a');
      write('b');
      write('c');
      final src = await open();
      final all = await src.list(remote.path);
      File(r('b')).deleteSync();
      final op = await operate(FileOperationKind.delete, src, all, (e, run) => deleteTree(src, e, run));
      expect((op.done, op.failed, op.stopped), (2, 1, false));
      expect(op.failures.single.path, r('b'));
      expect(op.failures.single.message, isNotEmpty);
      expect(remote.listSync(), isEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final recorded = (await env.activity.query(const ActivityFilter())).firstWhere((e) => e.action == 'delete');
      expect(recorded.outcome, ActivityOutcome.failure);
      expect('${recorded.summary}${recorded.details}', isNot(contains(remote.path)), reason: 'counts, not names');
    });

    test('text and too large files are previewed without reading all of them', () async {
      write('log.txt', '${'line\n' * 300000}end');
      File(r('huge.png')).openSync(mode: FileMode.write)
        ..truncateSync(PreviewLimits.imageBytes + 1)
        ..closeSync();
      final src = await open();
      final text = await loadPreview(src, await entry(src, 'log.txt')) as TextPreview;
      expect(text.cut, isTrue);
      expect(text.text.length, lessThanOrEqualTo(PreviewLimits.text));
      expect(await loadPreview(src, await entry(src, 'huge.png')), isA<NoPreview>());
      expect(await src.read(r('log.txt'), limit: 7), utf8.encode('line\nli'));
    });
  });

  group('permissions', () {
    test('special bits are set and shown', () async {
      Directory(r('shared')).createSync();
      final src = await open();
      await src.chmod(r('shared'), octal('3775'));
      expect(modeOf('shared'), '3775');
      expect(formatOctal((await entry(src, 'shared')).mode!), '3775');
      await src.chmod(r('shared'), octal('755'));
      expect(modeOf('shared'), '755');
    });

    test('with contents: folders and files each get theirs, links and their targets nothing', () async {
      write('outside.txt');
      write('tree/a.txt');
      write('tree/sub/b.txt');
      Directory(r('elsewhere')).createSync();
      Link(r('tree/sub/file-link')).createSync(r('outside.txt'));
      Link(r('tree/dir-link')).createSync(r('elsewhere'));
      for (final n in ['outside.txt', 'elsewhere']) {
        Process.runSync('chmod', ['700', r(n)]);
      }
      final src = await open();
      final op = await operate(FileOperationKind.permissions, src, [
        await entry(src, 'tree'),
      ], (e, run) => changePermissions(src, e, run, files: octal('640'), folders: octal('2750'), recursive: true));
      expect((op.done, op.failed, op.skippedLinks), (1, 0, 2));
      expect([modeOf('tree'), modeOf('tree/sub')], ['2750', '2750']);
      expect([modeOf('tree/a.txt'), modeOf('tree/sub/b.txt')], ['640', '640']);
      expect([modeOf('outside.txt'), modeOf('elsewhere')], ['700', '700'], reason: 'never through a link');
    });

    test('without contents only the chosen items change', () async {
      write('dir/in.txt');
      Process.runSync('chmod', ['600', r('dir/in.txt')]);
      final src = await open();
      await operate(FileOperationKind.permissions, src, [
        await entry(src, 'dir'),
      ], (e, run) => changePermissions(src, e, run, files: octal('644'), folders: octal('711'), recursive: false));
      expect([modeOf('dir'), modeOf('dir/in.txt')], ['711', '600']);
    });

    test('owner and group are changed by number, and one alone keeps the other', () async {
      write('tree/a.txt');
      write('outside.txt');
      Link(r('tree/link')).createSync(r('outside.txt'));
      final src = await open();
      String owner(String n) => (Process.runSync('stat', ['-c', '%u:%g', r(n)]).stdout as String).trim();
      final before = owner('outside.txt');
      Future<FileOperation> change({int? uid, int? gid}) async => operate(FileOperationKind.owner, src, [
        await entry(src, 'tree'),
      ], (e, run) => changeOwner(src, e, run, uid: uid, gid: gid, recursive: true));
      expect((await change(uid: 1234, gid: 2345)).failed, 0);
      expect([owner('tree'), owner('tree/a.txt')], ['1234:2345', '1234:2345']);
      expect((await change(gid: 77)).failed, 0);
      expect([owner('tree'), owner('tree/a.txt')], ['1234:77', '1234:77']);
      expect(owner('outside.txt'), before);
      final e = await entry(src, 'tree');
      expect((e.uid, e.gid), (1234, 77));

      // Listed before someone else changed the group: only the owner was
      // asked for, so theirs stays.
      Process.runSync('chown', ['1234:88', r('tree')]);
      await operate(FileOperationKind.owner, src, [
        e,
      ], (e, run) => changeOwner(src, e, run, uid: 4321, gid: null, recursive: false));
      expect(owner('tree'), '4321:88');
    }, skip: _isRoot ? false : 'only root may give files away');
  });

  test('search finds names in every folder, is bounded, and can be cancelled', () async {
    for (var i = 0; i < 30; i++) {
      write('d$i/deep/report-$i.txt');
    }
    Link(r('d0/loop')).createSync(remote.path);
    final src = await open();
    Future<(FileSearchResult, int)> search(String q, {int max = 1000, bool cancelFirst = false}) async {
      final hits = <FileSearchHit>[];
      final cancel = SizeCancellation();
      if (cancelFirst) cancel.cancel();
      final result = await searchFolder(src.sizeWalker, remote.path, q, hits: hits, cancellation: cancel, maxHits: max);
      return (result, hits.length);
    }

    expect((await search('REPORT')).$2, 30);
    expect((await search('report-2?.txt')).$2, 10);
    final (limited, count) = await search('report', max: 5);
    expect((limited.limited, count), (true, 5));
    expect((await search('report', cancelFirst: true)).$2, 0);
  });

  group('the session', () {
    test('a missing start folder leaves the home folder to go to', () async {
      final src = await open('sftp:gone');
      Future<void> start() async => src.list(await src.home());
      await expectLater(start(), throwsA(isA<AppException>()));
      expect(await src.list(await src.userHome()), isA<List<FileEntry>>());
    });

    test('the server chosen last wins, and the other connection is not left open', () async {
      final first = session().open('sftp:a');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await session().open('sftp:b');
      await first;
      expect(state().choice, 'sftp:b');
      expect(state().isConnected, isTrue);
      await until(() => connections() == 1, 'the first connection to close');
      expect(session().takeFailure(), isNull);
      await session().disconnect();
      await until(() => connections() == 0, 'the connection to close');
    });

    test('giving up while connecting leaves nothing open', () async {
      final opening = session().open('sftp:a');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(session().isOpen('sftp:a'), isTrue);
      await session().disconnect();
      await opening;
      expect(state().connecting || state().isConnected, isFalse);
      await until(() => connections() == 0, 'the connection to close');
    });

    test('a failure is kept for the page, once, and the server can be opened again', () async {
      await session().open('sftp:dead');
      expect(session().takeFailure()?.title, 'Could not open SFTP');
      expect(session().takeFailure(), isNull);
      expect(state().choice, 'sftp:dead');
      expect(session().isOpen('sftp:dead'), isFalse, reason: 'so opening it connects again');
      await open();
      await session().disconnect();
      expect(session().isOpen('sftp:a'), isFalse);
      await open();
    });

    test('a connection lost while no page is open is noticed', () async {
      // The SSH library reports a reset a second time, to nobody in
      // particular; the app logs that one.
      final opened = Completer<void>();
      runZonedGuarded(() => opened.complete(session().open('sftp:relayed')), (_, _) {});
      await opened.future;
      expect(container.read(sftpOpenServerProvider), 'relayed');
      relay.drop();
      await until(() => !state().isConnected && state().source == null, 'the loss to be noticed');
      expect(container.read(sftpOpenServerProvider), isNull);
      expect(session().isOpen('sftp:relayed'), isFalse);
      expect(session().takeFailure()?.title, 'SFTP disconnected');
      await open();
    });

    test('an SFTP channel the server ended is replaced when the browser opens again', () async {
      await open('ssh:ssh');
      final conn = state().connection!..retain();
      final first = await conn.sftp();
      unawaited(first.close());
      await expectLater(first.absolute('.'), throwsA(anything));
      await session().disconnect();
      expect(conn.isConnected, isTrue, reason: 'a terminal still uses it');
      final src = await open('ssh:ssh');
      expect(state().connection, same(conn));
      expect(await src.list(remote.path), isEmpty);
      await conn.release();
    });

    test('a delete goes on without the page, and stops when the session ends', () async {
      for (var i = 0; i < 600; i++) {
        write('many/d${i ~/ 20}/f$i');
      }
      final src = await open();
      final target = await entry(src, 'many');
      final operations = container.read(fileOperationsProvider.notifier);
      Future<bool> step(FileEntry e, OperationRun run) => deleteTree(src, e, run);
      final running = operations.run(FileOperationKind.delete, src, [target], step);
      expect(await operations.run(FileOperationKind.delete, src, [target], step), isNull, reason: 'one at a time');
      await until(() => (container.read(fileOperationsProvider)['sftp:a']?.contents ?? 0) > 0, 'the first files to go');
      await session().disconnect();
      final op = (await running)!;
      expect(op.stopped, isTrue);
      expect(op.failed, 0, reason: 'it stopped between files, not by losing its connection');
      expect(there('many'), isTrue);
    });

    test('open terminal here starts a shell in the folder, whatever its name', () async {
      const name = "it's \$HOME; \"x\"";
      Directory(r(name)).createSync();
      await open('sftp:a');
      await session().openTerminal(r(name));
      final ws = container.read(workspaceProvider.notifier);
      final origin = ws.sessions.single.origin as SshOrigin;
      // The line, run by a real shell: it ends up in that folder.
      final out = Process.runSync('sh', ['-c', '${origin.startupCommand}\npwd'], workingDirectory: '/');
      expect((out.stdout as String).trim(), r(name));
    });
  });
}

final bool _isRoot = !Platform.isWindows && (Process.runSync('id', ['-u']).stdout as String).trim() == '0';

/// Passes connections on to a server until told to drop them, as when a
/// network goes away.
class _Relay {
  _Relay._(this._listener, int target) {
    _listener.listen((client) async {
      final Socket server;
      try {
        server = await Socket.connect('127.0.0.1', target);
      } on SocketException {
        client.destroy();
        return;
      }
      _sockets.addAll([client, server]);
      void end() {
        client.destroy();
        server.destroy();
      }

      client.listen(server.add, onDone: end, onError: (_) => end());
      server.listen(client.add, onDone: end, onError: (_) => end());
    });
  }

  static Future<_Relay> start(int target) async =>
      _Relay._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), target);

  final ServerSocket _listener;
  final _sockets = <Socket>[];
  int get port => _listener.port;

  void drop() {
    for (final s in _sockets) {
      s.destroy();
    }
    _sockets.clear();
  }

  Future<void> close() async {
    drop();
    await _listener.close();
  }
}
