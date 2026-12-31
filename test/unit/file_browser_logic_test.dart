import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/core/security/shell.dart';
import 'package:handu_link/core/utilities/format.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/file_operations.dart';
import 'package:handu_link/features/sftp/file_preview.dart';
import 'package:handu_link/features/sftp/file_search.dart';
import 'package:handu_link/features/sftp/file_sort.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/folder_walk.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';
import 'package:handu_link/features/terminal/session_origin.dart';
import 'package:path/path.dart' as p;

FileEntry file(String name, {int? size, DateTime? modified}) =>
    FileEntry(name: name, path: '/$name', isDirectory: false, size: size, modified: modified);
FileEntry folder(String name) => FileEntry(name: name, path: '/$name', isDirectory: true);

void main() {
  group('sorting', () {
    List<String> sorted(List<FileEntry> entries, FileSortKey key, {bool descending = false}) => [
      for (final e in sortEntries(entries, key, descending: descending)) e.name,
    ];

    test('names go in the order people count, whatever their letter case', () {
      final names = ['file10', 'File2', 'file1', 'a', 'B', 'file02', 'file1b', 'x9y10', 'x9y9'];
      expect(sorted([for (final n in names) file(n)], FileSortKey.name), [
        'a', 'B', 'file1', 'file1b', 'File2', 'file02', 'file10', 'x9y9', 'x9y10', //
      ]);
      expect(naturalCompare('99999999999999999999998', '99999999999999999999999'), isNegative);
      expect(naturalCompare('a', 'a'), 0);
    });

    test('folders stay first either way round, and ties go by name', () {
      final day = DateTime(2026);
      final entries = [
        file('b.txt', size: 5, modified: day),
        folder('z'),
        file('a.log', size: 5, modified: day.add(const Duration(days: 1))),
        folder('y'),
        file('c.txt', size: 1),
      ];
      expect(sorted(entries, FileSortKey.size), ['y', 'z', 'c.txt', 'a.log', 'b.txt']);
      expect(sorted(entries, FileSortKey.size, descending: true), ['y', 'z', 'a.log', 'b.txt', 'c.txt']);
      expect(sorted(entries, FileSortKey.modified, descending: true), ['y', 'z', 'a.log', 'b.txt', 'c.txt']);
      expect(sorted(entries, FileSortKey.type), ['y', 'z', 'a.log', 'b.txt', 'c.txt']);
      expect(sorted(entries, FileSortKey.name, descending: true), ['z', 'y', 'c.txt', 'b.txt', 'a.log']);
    });

    test('the order and the hidden files of this computer are remembered', () {
      const s = AppSettings(fileSortKey: FileSortKey.modified, fileSortDescending: true, localShowHiddenFiles: true);
      final back = AppSettings.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>);
      expect(
        (back.fileSortKey, back.fileSortDescending, back.localShowHiddenFiles),
        (FileSortKey.modified, true, true),
      );
      final old = AppSettings.fromJson(const {});
      expect((old.fileSortKey, old.fileSortDescending, old.localShowHiddenFiles), (FileSortKey.name, false, false));
    });
  });

  test('permissions show setuid, setgid and sticky', () {
    int octal(String s) => int.parse(s, radix: 8);
    expect(formatPermissions(octal('4755')), 'rwsr-xr-x');
    expect(formatPermissions(octal('2770')), 'rwxrws---');
    expect(formatPermissions(octal('1777')), 'rwxrwxrwt');
    expect(formatPermissions(octal('7644')), 'rwSr-Sr-T');
    expect(formatOctal(octal('4755')), '4755');
    expect(formatOctal(octal('755')), '755');
  });

  group('open terminal here', () {
    test('quotes the folder, and refuses what no shell reads the same way', () {
      expect(changeFolderCommand('/srv/www'), 'cd -- /srv/www');
      expect(changeFolderCommand("/srv/it's; rm -rf \$HOME"), "cd -- '/srv/it'\\''s; rm -rf \$HOME'");
      expect(changeFolderCommand('/-n'), 'cd -- /-n');
      for (final bad in ['/a\nb', '/a\x03', '/a\x1b[A', '/a\x9b', r'/a\b', '/wow!', 'relative', '']) {
        expect(canTypeFolder(bad), isFalse, reason: jsonEncode(bad));
        expect(() => changeFolderCommand(bad), throwsArgumentError, reason: jsonEncode(bad));
      }
    });

    test('the shell goes to the folder before the startup command', () {
      const target = SshTarget(label: 'web', host: 'h', username: 'u', startupCommand: 'tmux');
      expect(const SshOrigin(target).startupCommand, 'tmux');
      expect(SshOrigin(target.copyWith(startFolder: '/srv/my files')).startupCommand, "cd -- '/srv/my files'\ntmux");
    });
  });

  group('search', () {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('search');
      for (final name in ['a/b/App.log', 'a/app.txt', 'a/.hidden/app.log', 'other.txt']) {
        File(p.join(dir.path, name))
          ..createSync(recursive: true)
          ..writeAsStringSync('x');
      }
    });
    tearDown(() => dir.deleteSync(recursive: true));

    Future<(FileSearchResult, List<String>)> search(String query, {int maxHits = 1000, String? root}) async {
      final hits = <FileSearchHit>[];
      final r = await searchFolder(
        const LocalSizeWalkSource(),
        root ?? dir.path,
        query,
        hits: hits,
        cancellation: SizeCancellation(),
        maxHits: maxHits,
      );
      return (r, [for (final h in hits) p.posix.joinAll(p.split(p.relative(h.path, from: dir.path)))]..sort());
    }

    test('part of a name, or a pattern for all of it', () async {
      expect((await search('APP')).$2, ['a/.hidden/app.log', 'a/app.txt', 'a/b/App.log']);
      expect((await search('*.log')).$2, ['a/.hidden/app.log', 'a/b/App.log']);
      expect((await search('app.tx?')).$2, ['a/app.txt']);
      expect((await search('p.tx?')).$2, isEmpty, reason: 'a pattern is the whole name');
      expect(nameMatcher('a+(b')('xA+(B)'), isTrue, reason: 'nothing else is special');
      expect((await search('b')).$2, ['a/b'], reason: 'folders are found too');
    });

    test('stops at the most results it lists, and says why a folder cannot be searched', () async {
      final (r, hits) = await search('app', maxHits: 2);
      expect(r.limited, isTrue);
      expect(hits, hasLength(2));
      final (missing, _) = await search('app', root: p.join(dir.path, 'gone'));
      expect(missing.error, isNotNull);
      expect(missing.limited, isFalse);
    });

    test('a loop of links is not followed', () async {
      Link(p.join(dir.path, 'a', 'loop')).createSync(dir.path);
      final (r, hits) = await search('app.txt');
      expect(hits, ['a/app.txt']);
      expect(r.running, isFalse);
      expect((await search('loop')).$2, ['a/loop']);
    }, skip: Platform.isWindows ? 'links need a privilege' : false);
  });

  group('typed paths', () {
    const src = LocalFileSource();
    test('~, relative and absolute paths', () async {
      final home = await src.userHome();
      expect(await resolveTypedPath(src, '/srv', '~'), p.normalize(home));
      expect(await resolveTypedPath(src, '/srv', '~/x'), p.join(home, 'x'));
      expect(await resolveTypedPath(src, '/srv/www', ' ../logs '), '/srv/logs');
      expect(await resolveTypedPath(src, '/srv/www', '/etc/'), '/etc');
      expect(await resolveTypedPath(src, '/srv', '~bob'), '/srv/~bob');
    });
  }, skip: Platform.isWindows ? 'POSIX paths' : false);

  group('files on this computer', () {
    const src = LocalFileSource();
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('local'));
    tearDown(() => dir.deleteSync(recursive: true));
    String at(String name) => p.join(dir.path, name);

    test('a new file never replaces what is there', () async {
      await src.createFile(at('new.txt'));
      expect(File(at('new.txt')).readAsStringSync(), '');
      File(at('new.txt')).writeAsStringSync('kept');
      await expectLater(src.createFile(at('new.txt')), throwsA(isA<AppException>()));
      expect(File(at('new.txt')).readAsStringSync(), 'kept');
    });

    test('a link whose target is gone is shown as one, without a size of -1', () async {
      Link(at('broken')).createSync('missing');
      Link(at('good')).createSync(dir.path);
      final by = {for (final e in await src.list(dir.path)) e.name: e};
      final broken = by['broken']!;
      expect((broken.isBroken, broken.linkTarget), (true, 'missing'));
      expect((broken.size, broken.modified, broken.mode), (null, null, null));
      expect((by['good']!.isBroken, by['good']!.isDirectory, by['good']!.linkTarget), (false, true, dir.path));
      await src.delete(broken);
      expect(FileSystemEntity.typeSync(at('broken'), followLinks: false), FileSystemEntityType.notFound);
    }, skip: Platform.isWindows ? 'links need a privilege' : false);

    test('a link to a device is not broken, and the device is not read', () async {
      Link(at('masked')).createSync('/dev/null');
      final e = (await src.list(dir.path)).single;
      expect((e.isBroken, e.isSpecial, e.linkTarget), (false, true, '/dev/null'));
    }, skip: Platform.isWindows ? 'no devices' : false);

    test('a folder is deleted with names that are not UTF-8 in it', () async {
      final folder = at('old');
      Process.runSync('bash', [
        '-c',
        r'''mkdir -p "$1/sub"; touch "$1/sub/"$'caf\xe9' "$1/a"; mkfifo "$1/pipe"''',
        '-',
        folder,
      ]);
      expect(Directory(p.join(folder, 'sub')).listSync(), hasLength(1));
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final op = await container
          .read(fileOperationsProvider.notifier)
          .run(FileOperationKind.delete, src, await src.list(dir.path), (e, run) => deleteTree(src, e, run));
      expect(op!.failures, isEmpty);
      expect(op.done, 1);
      expect(Directory(folder).existsSync(), isFalse);
    }, skip: !Platform.isLinux);

    test('special permission bits are set, kept and cleared', () async {
      Directory(at('shared')).createSync();
      Future<int> mode() async => (await src.stat(at('shared'))).mode!;
      await src.chmod(at('shared'), int.parse('3775', radix: 8));
      expect(formatOctal(await mode()), '3775');
      await src.chmod(at('shared'), int.parse('755', radix: 8));
      expect(formatOctal(await mode()), '755');
    }, skip: Platform.isWindows ? 'no permissions' : false);

    test('reads only as much as asked, and no pipes', () async {
      File(at('big')).writeAsBytesSync(Uint8List(5000));
      expect(await src.read(at('big'), limit: 100), hasLength(100));
      await expectLater(src.read(dir.path, limit: 1), throwsA(isA<AppException>()));
      if (!Platform.isWindows) {
        expect(Process.runSync('mkfifo', [at('pipe')]).exitCode, 0);
        await expectLater(
          src.read(at('pipe'), limit: 1).timeout(const Duration(seconds: 5)),
          throwsA(isA<AppException>()),
        );
      }
    });
  });

  group('preview', () {
    TextPreview text(List<int> bytes, {bool cut = false}) =>
        textPreview(Uint8List.fromList(bytes), cut: cut) as TextPreview;

    test('text in UTF-8 or Latin-1, without what would control how it is drawn', () {
      expect(text(utf8.encode('grüße\r\n\tcode\n')).text, 'grüße\n    code');
      expect(text([0x67, 0x72, 0xFC, 0xDF, 0x65]).text, 'grüße');
      expect(text(utf8.encode('a\u202Eb')).text, isNot(contains('\u202E')));
      // The cut falls inside a character, which is left out.
      final euros = utf8.encode('€€');
      expect(text(euros.sublist(0, 5), cut: true).text, '€');
      expect(text(euros, cut: true).text, '€', reason: 'the last one may be whole, and is not missed');
    });

    test('says why there is nothing to show', () {
      String why(List<int> bytes) => (textPreview(Uint8List.fromList(bytes), cut: false) as NoPreview).reason;
      expect(why([]), 'This file is empty.');
      expect(why([0x7F, 0x45, 0x4C, 0x46, 0]), contains('not text'));
      expect(why([1, 2, 3, 0xFF, 4, 5]), contains('not text'));
    });
  });
}
