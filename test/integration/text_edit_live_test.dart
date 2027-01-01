@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/core/utilities/format.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/sftp_session.dart';
import 'package:handu_link/features/sftp/text_content.dart';
import 'package:handu_link/features/sftp/text_file_edit.dart';
import 'package:handu_link/features/sftp/transfer_partial.dart';
import 'package:handu_link/features/terminal/workspace_controller.dart';
import 'package:path/path.dart' as p;

import '../support/cuttable_relay.dart';
import '../support/test_env.dart';
import '../support/test_sshd.dart';

/// Opening and saving text files against a real sshd: what the editor calls.
void main() {
  if (!TestSshd.available) {
    test('text editing', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }

  late TestSshd sshd;
  late CuttableRelay relay;
  late TestEnv env;
  late ProviderContainer container;
  late Directory dir;
  late String keyId;
  setUpAll(() async {
    // Without a shell, so that an account made for services can log in too.
    sshd = await TestSshd.start(extraConfig: ['ForceCommand internal-sftp']);
  });
  tearDownAll(() => sshd.dispose());

  String r(String name) => p.join(dir.path, name);
  void write(String name, String text, [String mode = '644']) {
    File(r(name)).writeAsStringSync(text);
    Process.runSync('chmod', [mode, r(name)]);
  }

  String read(String name) => utf8.decode(File(r(name)).readAsBytesSync());
  String modeOf(String name) => formatOctal(FileStat.statSync(r(name)).mode & 0xFFF);
  int inode(String name) => int.parse('${Process.runSync('stat', ['-c', '%i', r(name)]).stdout}'.trim());
  List<String> leftovers() => [
    for (final e in dir.listSync(recursive: true, followLinks: false))
      if (TransferPartial.isPartial(p.basename(e.path))) e.path,
  ];

  Future<void> addServer(String id, String user, {int? port}) => env.sftpProfiles.upsert(
    SftpProfile(
      id: id,
      name: id,
      host: '127.0.0.1',
      port: port ?? relay.port,
      username: user,
      authMethod: AuthMethod.publicKey,
      keyId: keyId,
      keepAliveSeconds: 0,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    ),
  );

  setUp(() async {
    dir = Directory(Directory.systemTemp.createTempSync('text-edit-').resolveSymbolicLinksSync());
    relay = await CuttableRelay.start(sshd.port);
    env = TestEnv();
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(env.db),
        secretStoreProvider.overrideWithValue(env.secrets),
        sshInteractionProvider.overrideWithValue(ScriptedInteraction()),
      ],
    );
    final pem = await sshd.createClientKey('edit_${DateTime.now().microsecondsSinceEpoch}');
    keyId = (await env.vault.importKey(label: 'k', privatePem: pem)).id;
    await addServer('me', sshd.user);
  });

  tearDown(() async {
    relay.refuse = false;
    await container.read(sftpSessionProvider.notifier).disconnect();
    await container.read(connectionManagerProvider).dispose();
    container.dispose();
    await relay.close();
    await env.dispose();
    Process.runSync('chmod', ['-R', 'u+rwX', dir.path]);
    dir.deleteSync(recursive: true);
  });

  Future<FileSource> connect([String id = 'me']) async {
    final session = container.read(sftpSessionProvider.notifier);
    await session.open('sftp:$id');
    expect(session.takeFailure()?.error, isNull);
    return container.read(sftpSessionProvider).source!;
  }

  final asked = <SaveHurdle>[];
  setUp(asked.clear);
  AskSaveWay answer(SaveWay? way) => (hurdle) async {
    asked.add(hurdle);
    return way;
  };
  Future<SaveWay?> unasked(SaveHurdle hurdle) async => fail('asked about $hurdle');
  Uint8List encoded(TextFileEdit edit, String text) => edit.content.encode(text);

  test('a save keeps the permissions and leaves nothing behind', () async {
    write('app.conf', 'port=1\n', '640');
    write('run.sh', 'echo 1\n', '4755');
    final src = await connect();
    for (final (name, mode) in [('app.conf', '640'), ('run.sh', '4755')]) {
      final before = inode(name);
      final edit = await TextFileEdit.open(src, r(name));
      expect(await edit.save(src, encoded(edit, 'changed\n'), ask: unasked), isTrue);
      expect((read(name), modeOf(name)), ('changed\n', mode));
      expect(inode(name), isNot(before), reason: 'replaced in one step, not written over');
      // Its own save is no change by somebody else.
      expect(await edit.save(src, encoded(edit, 'again\n'), ask: unasked), isTrue);
      expect((read(name), modeOf(name)), ('again\n', mode));
    }
    expect(leftovers(), isEmpty);
  });

  test('a link stays a link, and the file it leads to is saved where it is', () async {
    Directory(r('real')).createSync();
    write('real/site.conf', 'old\n', '600');
    Link(r('one')).createSync('real/site.conf');
    Link(r('two')).createSync('one');
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('two'));
    expect((edit.path, edit.target), (r('two'), r('real/site.conf')));
    expect(await edit.save(src, encoded(edit, 'new\n'), ask: unasked), isTrue);
    expect((Link(r('two')).targetSync(), Link(r('one')).targetSync()), ('one', 'real/site.conf'));
    expect((read('real/site.conf'), modeOf('real/site.conf')), ('new\n', '600'));
    expect(leftovers(), isEmpty);
  });

  test('line ends, a missing last one and the byte order mark are kept', () async {
    File(r('win.ini')).writeAsBytesSync([0xEF, 0xBB, 0xBF, ...utf8.encode('[a]\r\nb=1')]);
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('win.ini'));
    expect(edit.content.text, '[a]\nb=1');
    await edit.save(src, encoded(edit, '[a]\nb=2\nc=grün'), ask: unasked);
    expect(File(r('win.ini')).readAsBytesSync(), [0xEF, 0xBB, 0xBF, ...utf8.encode('[a]\r\nb=2\r\nc=grün')]);
    await edit.save(src, encoded(edit, ''), ask: unasked);
    expect(File(r('win.ini')).readAsBytesSync(), [0xEF, 0xBB, 0xBF]);
  });

  test('a file changed or deleted meanwhile is never overwritten unasked', () async {
    write('a.txt', 'mine\n');
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('a.txt'));
    final mine = encoded(edit, 'my edit\n');
    Future<EditConflict> conflict({EditConflict? replacing}) async {
      try {
        await edit.save(src, mine, ask: unasked, replacing: replacing);
      } on EditConflict catch (e) {
        return e;
      }
      fail('saved over a change');
    }

    // Same size and time: only the content tells.
    final time = File(r('a.txt')).lastModifiedSync();
    File(r('a.txt'))
      ..writeAsStringSync('hers\n')
      ..setLastModifiedSync(time);
    final first = await conflict();
    expect(first.isGone, isFalse);
    expect(read('a.txt'), 'hers\n');

    // What the user agreed to replace was her version, not the next one.
    write('a.txt', 'hers, second\n');
    final second = await conflict(replacing: first);
    expect(read('a.txt'), 'hers, second\n');
    expect(await edit.save(src, mine, ask: unasked, replacing: second), isTrue);
    expect(read('a.txt'), 'my edit\n');

    write('a.txt', 'third\n');
    await edit.reload(src);
    expect(edit.content.text, 'third\n');
    expect(await edit.save(src, encoded(edit, 'on top\n'), ask: unasked), isTrue);

    Process.runSync('chmod', ['600', r('a.txt')]);
    expect(await edit.save(src, encoded(edit, 'x\n'), ask: unasked), isTrue, reason: 'only the permissions changed');
    expect(modeOf('a.txt'), '600', reason: 'and the new ones are kept');
    File(r('a.txt')).deleteSync();
    final gone = await conflict();
    expect(gone.isGone, isTrue);
    expect(File(r('a.txt')).existsSync(), isFalse);
    expect(await edit.save(src, mine, ask: unasked, replacing: gone), isTrue);
    expect((read('a.txt'), modeOf('a.txt')), ('my edit\n', '600'));
    expect(leftovers(), isEmpty);
  });

  test('a connection lost at any point of a save leaves a whole file, and the text is saved after', () async {
    final old = 'old line\n' * 4000;
    final fresh = 'new line\n' * 12000;
    var whole = 0;
    // From the first requests, through the content, to the last ones.
    for (final after in [100, 700, 3000, 60000, 108500, 109200, 110000]) {
      write('big.conf', old, '640');
      final src = await connect();
      final edit = await TextFileEdit.open(src, r('big.conf'));
      final bytes = encoded(edit, fresh);
      final cut = relay.cutAfter(upBytes: after, thenRefuse: true);
      final saving = edit.save(src, bytes, ask: unasked).then<Object?>((ok) => ok, onError: (Object e) => e);
      final outcome = await saving;
      if (outcome == true) {
        relay.cut();
      } else {
        expect(outcome, isNot(isA<EditConflict>()), reason: 'cut after $after');
      }
      await cut;
      expect([old, fresh], contains(read('big.conf')), reason: 'cut after $after');
      if (read('big.conf') == old) whole++;

      relay.refuse = false;
      final again = await connect();
      expect(identical(again, src), isFalse);
      expect(await edit.save(again, bytes, ask: unasked), isTrue, reason: 'cut after $after');
      expect((read('big.conf'), modeOf('big.conf')), (fresh, '640'));
      expect(leftovers(), isEmpty, reason: 'cut after $after');
    }
    expect(whole, greaterThan(2), reason: 'the saves were really cut');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('what a cut save left is removed when the editor closes', () async {
    write('big.conf', 'old\n');
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('big.conf'));
    final cut = relay.cutAfter(upBytes: 60000);
    await expectLater(edit.save(src, encoded(edit, 'new line\n' * 12000), ask: unasked), throwsA(anything));
    await cut;
    final left = leftovers().single;
    expect(formatOctal(FileStat.statSync(left).mode & 0xFFF), '600', reason: 'nobody else reads it');
    await edit.cleanUp(await connect());
    expect(leftovers(), isEmpty);
    expect(read('big.conf'), 'old\n');
  });

  test('a change of the same size and time made during the question is not lost', () async {
    write('a.txt', 'port=1\n');
    Process.runSync('ln', [r('a.txt'), r('b.txt')]);
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('a.txt'));
    final time = File(r('a.txt')).lastModifiedSync();
    await expectLater(
      edit.save(
        src,
        encoded(edit, 'port=3\n'),
        ask: (_) async {
          File(r('a.txt'))
            ..writeAsStringSync('port=2\n')
            ..setLastModifiedSync(time);
          return SaveWay.inPlace;
        },
      ),
      throwsA(isA<EditConflict>()),
    );
    expect(read('a.txt'), 'port=2\n');
  });

  test('a file put there meanwhile is looked at for hard links again', () async {
    write('a.txt', 'mine\n');
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('a.txt'));
    // The names are counted after the file was opened.
    Future<void> counted() => Future<void>.delayed(const Duration(milliseconds: 500));
    await counted();
    write('new', 'hers');
    Process.runSync('ln', [r('new'), r('other-hers')]);
    File(r('new')).renameSync(r('a.txt'));
    EditConflict? conflict;
    try {
      await edit.save(src, encoded(edit, 'x\n'), ask: unasked);
    } on EditConflict catch (e) {
      conflict = e;
    }
    expect(await edit.save(src, encoded(edit, 'x\n'), ask: answer(SaveWay.inPlace), replacing: conflict), isTrue);
    expect(asked, [SaveHurdle.hardLinked]);
    expect(read('other-hers'), 'x\n');

    write('b.txt', 'mine\n');
    final second = await TextFileEdit.open(src, r('b.txt'));
    await counted();
    File(r('b.txt')).deleteSync();
    File(r('a.txt')).copySync(r('c.txt'));
    Process.runSync('ln', [r('c.txt'), r('b.txt')]);
    await second.reload(src);
    asked.clear();
    expect(await second.save(src, encoded(second, 'y\n'), ask: answer(SaveWay.inPlace)), isTrue);
    expect(asked, [SaveHurdle.hardLinked]);
    expect(read('c.txt'), 'y\n');
  });

  test('a text that grew past the limit is still known as its own', () async {
    write('a.txt', 'small\n');
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('a.txt'));
    expect(await edit.save(src, encoded(edit, 'x' * (TextContent.maxBytes + 5000)), ask: unasked), isTrue);
    expect(await edit.save(src, encoded(edit, 'small again\n'), ask: unasked), isTrue);
    expect(read('a.txt'), 'small again\n');
  });

  test('saving under another name also clears what a cut save left', () async {
    write('big.conf', 'old\n');
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('big.conf'));
    final cut = relay.cutAfter(upBytes: 60000);
    final bytes = encoded(edit, 'new line\n' * 12000);
    await expectLater(edit.save(src, bytes, ask: unasked), throwsA(anything));
    await cut;
    expect(leftovers(), hasLength(1));
    await edit.saveAs(await connect(), r('copy.conf'), bytes);
    expect(leftovers(), isEmpty);
  });

  test('on a server that cannot replace in one step, a cut save never costs the file', () async {
    final plain = await TestSshd.start(
      extraConfig: ['Match all', 'ForceCommand /usr/lib/openssh/sftp-server -P posix-rename'],
    );
    addTearDown(plain.dispose);
    final wire = await CuttableRelay.start(plain.port);
    addTearDown(wire.close);
    final pem = await plain.createClientKey('plain');
    keyId = (await env.vault.importKey(label: 'plain', privatePem: pem)).id;
    await addServer('plain', plain.user, port: wire.port);

    write('a.conf', 'old\n', '640');
    var src = await connect('plain');
    var edit = await TextFileEdit.open(src, r('a.conf'));
    // What a whole save takes, to cut inside its last steps.
    wire.reset();
    expect(await edit.save(src, encoded(edit, 'new\n'), ask: unasked), isTrue);
    final whole = wire.up;
    expect((read('a.conf'), modeOf('a.conf')), ('new\n', '640'));
    expect(leftovers(), isEmpty);

    var aside = 0;
    for (var after = whole - 700; after < whole; after += 40) {
      write('a.conf', 'old\n', '640');
      src = await connect('plain');
      edit = await TextFileEdit.open(src, r('a.conf'));
      final cut = wire.cutAfter(upBytes: after);
      final saving = edit.save(src, encoded(edit, 'new\n'), ask: unasked).then<Object?>((ok) => ok, onError: (e) => e);
      if (await saving == true) wire.cut();
      await cut;
      if (!File(r('a.conf')).existsSync()) aside++;
      // Closed without saving again.
      await edit.cleanUp(await connect('plain'));
      expect(File(r('a.conf')).existsSync(), isTrue, reason: 'cut after $after of $whole');
      expect(['old\n', 'new\n'], contains(read('a.conf')));
      expect(leftovers(), isEmpty, reason: 'cut after $after of $whole');
    }
    expect(aside, greaterThan(0), reason: 'some cuts came between the two renames');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a read-only file is refused and stays as it is; the text goes under another name', () async {
    write('locked.conf', 'old\n', '444');
    write('taken.conf', 'other\n');
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('locked.conf'));
    expect(edit.isReadOnly, isTrue);
    final bytes = encoded(edit, 'new\n');
    await expectLater(
      edit.save(src, bytes, ask: unasked),
      throwsA(isA<AppException>().having((e) => e.message, 'message', contains('read-only'))),
    );
    expect((read('locked.conf'), modeOf('locked.conf')), ('old\n', '444'));
    await expectLater(edit.saveAs(src, r('taken.conf'), bytes), throwsA(isA<AppException>()));
    expect(read('taken.conf'), 'other\n');
    expect(edit.path, r('locked.conf'));

    await edit.saveAs(src, r('copy.conf'), bytes);
    expect((read('copy.conf'), edit.path), ('new\n', r('copy.conf')));
    expect(leftovers(), isEmpty);
  });

  test('hard links are written in place, but only when agreed to', () async {
    write('a.txt', 'one longer text\n', '600');
    Process.runSync('ln', [r('a.txt'), r('b.txt')]);
    final src = await connect();
    final edit = await TextFileEdit.open(src, r('a.txt'));
    expect(await edit.save(src, encoded(edit, 'two\n'), ask: answer(null)), isFalse);
    expect(read('a.txt'), 'one longer text\n');
    expect(await edit.save(src, encoded(edit, 'two\n'), ask: answer(SaveWay.inPlace)), isTrue);
    expect(asked, [SaveHurdle.hardLinked, SaveHurdle.hardLinked]);
    expect((read('a.txt'), read('b.txt'), modeOf('b.txt')), ('two\n', 'two\n', '600'));
    expect(inode('a.txt'), inode('b.txt'));
  });

  test('odd names are saved as they are', () async {
    const odd = ['-rf', 'a b', "it's \$HOME;`id`", 'line\nbreak', 'grüße 日本', r'back\slash', '*?[x]', '~'];
    final src = await connect();
    for (final n in [...odd, 'ü' * 127]) {
      write(n, 'old');
      final edit = await TextFileEdit.open(src, r(n));
      expect(await edit.save(src, encoded(edit, 'new $n'), ask: unasked), isTrue, reason: n);
      expect(read(n), 'new $n');
    }
    expect(dir.listSync(), hasLength(odd.length + 1));
  });

  test('large, binary and other files are refused with the reason', () async {
    File(r('big')).writeAsBytesSync(List.filled(TextContent.maxBytes + 1, 0x61));
    File(r('png')).writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 0, 0, 1]);
    File(r('latin')).writeAsBytesSync(latin1.encode('grün'));
    Process.runSync('mkfifo', [r('pipe')]);
    Directory(r('folder')).createSync();
    Link(r('to-big')).createSync('big');
    final src = await connect();
    for (final (name, why) in [
      ('big', 'larger than'),
      ('to-big', 'larger than'),
      ('png', 'not UTF-8'),
      ('latin', 'not valid UTF-8'),
      ('pipe', 'regular files'),
      ('folder', 'regular files'),
    ]) {
      await expectLater(
        TextFileEdit.open(src, r(name)),
        throwsA(isA<NotEditable>().having((e) => e.message, 'message', contains(why))),
        reason: name,
      );
    }
    await expectLater(TextFileEdit.open(src, r('missing')), throwsA(isA<AppException>()));
  });

  group('as a user who may not do everything', () {
    setUp(() async {
      if (!_isRoot) return;
      // The account reads its keys, and reaches the files, by itself.
      Process.runSync('chmod', ['755', sshd.dir.path, dir.path]);
      Process.runSync('chmod', ['644', sshd.authorizedKeys]);
      await addServer('nobody', 'nobody');
    });
    void own(String owner, String name) => expect(Process.runSync('chown', [owner, r(name)]).exitCode, 0);

    test('a folder that takes no new files: in place, once agreed', () async {
      write('app.conf', 'old, and longer\n', '600');
      own('nobody', 'app.conf');
      final src = await connect('nobody');
      final edit = await TextFileEdit.open(src, r('app.conf'));
      expect(await edit.save(src, encoded(edit, 'new\n'), ask: answer(null)), isFalse);
      expect(read('app.conf'), 'old, and longer\n');
      expect(await edit.save(src, encoded(edit, 'new\n'), ask: answer(SaveWay.inPlace)), isTrue);
      expect(asked, [SaveHurdle.folder, SaveHurdle.folder]);
      expect((read('app.conf'), modeOf('app.conf')), ('new\n', '600'));
      await expectLater(
        edit.saveAs(src, r('other.conf'), encoded(edit, 'new\n')),
        throwsA(isA<AppException>().having((e) => e.message, 'message', contains('permission'))),
      );
    });

    test('an owner that cannot be kept is said, and in place keeps it', () async {
      Directory(r('shared')).createSync();
      Process.runSync('chmod', ['777', r('shared')]);
      write('shared/app.conf', 'old\n', '666');
      String owner() => '${Process.runSync('stat', ['-c', '%U', r('shared/app.conf')]).stdout}'.trim();
      final src = await connect('nobody');
      final edit = await TextFileEdit.open(src, r('shared/app.conf'));
      expect(await edit.save(src, encoded(edit, 'a\n'), ask: answer(null)), isFalse);
      expect(read('shared/app.conf'), 'old\n');
      expect(leftovers(), isEmpty);
      expect(await edit.save(src, encoded(edit, 'a\n'), ask: answer(SaveWay.inPlace)), isTrue);
      expect((read('shared/app.conf'), owner()), ('a\n', 'root'));
      expect(await edit.save(src, encoded(edit, 'b\n'), ask: answer(SaveWay.replace)), isTrue);
      expect((read('shared/app.conf'), owner(), modeOf('shared/app.conf')), ('b\n', 'nobody', '666'));
      expect(asked.toSet(), {SaveHurdle.ownership});
      expect(leftovers(), isEmpty);
    });

    test('a link of someone else in a folder all may write to is not saved through', () async {
      Directory(r('shared')).createSync();
      Process.runSync('chmod', ['1777', r('shared')]);
      write('mine.conf', 'old\n');
      Link(r('shared/a')).createSync(r('mine.conf'));
      final src = await connect();
      final edit = await TextFileEdit.open(src, r('shared/a'));
      expect(Process.runSync('chown', ['-h', '65534', r('shared/a')]).exitCode, 0);
      await expectLater(
        edit.save(src, encoded(edit, 'new\n'), ask: unasked),
        throwsA(isA<AppException>().having((e) => e.message, 'message', contains('belongs to another user'))),
      );
      expect(read('mine.conf'), 'old\n');
      // The user's own is followed there too.
      Process.runSync('chown', ['-h', '0', r('shared/a')]);
      expect(await edit.save(src, encoded(edit, 'new\n'), ask: unasked), isTrue);
      expect(read('mine.conf'), 'new\n');
    });

    test('a file of others is refused and stays as it is', () async {
      Process.runSync('chmod', ['777', dir.path]);
      write('app.conf', 'old\n');
      final src = await connect('nobody');
      final edit = await TextFileEdit.open(src, r('app.conf'));
      await expectLater(
        edit.save(src, encoded(edit, 'new\n'), ask: unasked),
        throwsA(isA<AppException>().having((e) => e.message, 'message', contains('do not have permission'))),
      );
      expect(read('app.conf'), 'old\n');
      expect(leftovers(), isEmpty);
    });

    test('an owner the user may set is kept', () async {
      write('app.conf', 'old\n', '640');
      own('nobody', 'app.conf');
      final src = await connect();
      final edit = await TextFileEdit.open(src, r('app.conf'));
      expect(await edit.save(src, encoded(edit, 'new\n'), ask: unasked), isTrue);
      final owner = '${Process.runSync('stat', ['-c', '%U %a', r('app.conf')]).stdout}'.trim();
      expect((read('app.conf'), owner), ('new\n', 'nobody 640'));
    });
  }, skip: _isRoot ? false : 'only root can give files to another account');

  test('files on this computer are saved the same way', () async {
    write('local.conf', 'old\r\n', '640');
    Link(r('link')).createSync('local.conf');
    const src = LocalFileSource();
    final edit = await TextFileEdit.open(src, r('link'));
    expect(await edit.save(src, encoded(edit, 'new\n'), ask: unasked), isTrue);
    expect((read('local.conf'), modeOf('local.conf')), ('new\r\n', '640'));
    expect(Link(r('link')).targetSync(), 'local.conf');
    write('local.conf', 'hers');
    await expectLater(edit.save(src, encoded(edit, 'x'), ask: unasked), throwsA(isA<EditConflict>()));
    await edit.reload(src);
    Process.runSync('ln', [r('local.conf'), r('second')]);
    final linked = await TextFileEdit.open(src, r('second'));
    expect(await linked.save(src, encoded(linked, 'both'), ask: answer(SaveWay.inPlace)), isTrue);
    expect(asked, [SaveHurdle.hardLinked]);
    expect(read('local.conf'), 'both');
    expect(leftovers(), isEmpty);
  });
}

final bool _isRoot = (Process.runSync('id', ['-u']).stdout as String).trim() == '0';
