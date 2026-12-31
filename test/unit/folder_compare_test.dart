import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/transfer.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/folder_compare.dart';
import 'package:handu_link/features/sftp/folder_walk.dart';
import 'package:handu_link/features/sftp/sync_plan.dart';
import 'package:path/path.dart' as p;

/// Comparing and planning, with two folders of this computer as the sides.
void main() {
  late Directory dir;
  final noon = DateTime(2024, 5, 6, 12);
  setUp(() {
    dir = Directory(Directory.systemTemp.createTempSync('compare-').resolveSymbolicLinksSync());
    for (final side in ['here', 'server']) {
      Directory(p.join(dir.path, side)).createSync();
    }
  });
  tearDown(() => dir.deleteSync(recursive: true));

  void write(String side, String name, String text, [int seconds = 0]) => File(p.join(dir.path, side, name))
    ..createSync(recursive: true)
    ..writeAsStringSync(text)
    ..setLastModifiedSync(noon.add(Duration(seconds: seconds)));

  Future<FolderComparison> compare({bool ignoreCase = false, int maxEntries = 1000}) async => (await compareFolders(
    local: const LocalFileSource(),
    localRoot: p.join(dir.path, 'here'),
    remote: const LocalFileSource(),
    remoteRoot: p.join(dir.path, 'server'),
    cancellation: SizeCancellation(),
    ignoreCase: ignoreCase,
    maxEntries: maxEntries,
  ))!;

  Map<String, DifferenceKind> kinds(FolderComparison c) => {for (final d in c.differences) d.path: d.kind};
  Set<String> all(FolderComparison c) => {for (final d in c.differences) d.path};
  SyncPlan plan(FolderComparison c, SyncDirection direction, {Set<String>? chosen, bool mirror = false}) =>
      SyncPlan.of(c, direction, chosen: chosen ?? all(c), mirror: mirror);
  List<String> paths(Iterable<SyncAction> actions) => [for (final a in actions) a.path];

  /// One of every kind.
  Future<FolderComparison> everything() {
    write('here', 'only-here/a', 'a');
    write('server', 'only-server/b', 'b');
    for (final (name, here, server, offset) in [
      ('same', 'x', 'y', 2),
      ('newer-here', 'xx', 'y', 3),
      ('newer-server', 'xx', 'y', -3),
      ('touched', 'x', 'x', -10),
      ('size', 'xx', 'y', 2),
    ]) {
      write('here', name, here, offset);
      write('server', name, server);
    }
    write('here', 'thing', 'a file');
    write('server', 'thing/inside', 'in a folder');
    return compare();
  }

  test('each kind of difference is found, with two seconds of tolerance', () async {
    final c = await everything();
    expect(kinds(c), {
      'newer-here': DifferenceKind.newerHere,
      'newer-server': DifferenceKind.newerServer,
      'only-here': DifferenceKind.onlyHere,
      'only-here/a': DifferenceKind.onlyHere,
      'only-server': DifferenceKind.onlyServer,
      'only-server/b': DifferenceKind.onlyServer,
      'size': DifferenceKind.otherSize,
      'thing': DifferenceKind.otherKind,
      'touched': DifferenceKind.otherTime,
    });
    expect(c.same.keys, ['same']);
    expect(c.isComplete, isTrue);
  });

  test('uploading takes this side, but leaves newer files unticked', () async {
    final it = plan(await everything(), SyncDirection.upload);
    expect(it.copies.every((a) => a.onServer), isTrue);
    expect(paths(it.copies), ['newer-here', 'newer-server', 'only-here', 'only-here/a', 'size', 'touched']);
    expect(paths(it.copies.where((a) => a.replacesNewer)), ['newer-server', 'touched']);
    expect(paths(it.usual), ['newer-here', 'only-here', 'only-here/a', 'size']);
    expect(it.undecided.single.path, 'thing');
    expect(it.deletions, isEmpty, reason: 'nothing is deleted unless asked for');
    expect(it.leftAlone, 2);
    final t = it.totals(it.usual);
    expect((t.uploads, t.downloads, t.replaced, t.folders, t.bytes, t.deletions), (3, 0, 2, 1, 5, 0));
  });

  test('both ways, the newer one wins and what cannot be told is left to the user', () async {
    final it = plan(await everything(), SyncDirection.both, mirror: true);
    expect(
      {for (final a in it.copies) a.path: a.onServer},
      {
        'newer-here': true,
        'newer-server': false,
        'only-here': true,
        'only-here/a': true,
        'only-server': false,
        'only-server/b': false,
        'touched': false,
      },
    );
    expect(it.copies.any((a) => a.replacesNewer), isFalse);
    expect([for (final u in it.undecided) u.path], ['size', 'thing']);
    expect(it.deletions, isEmpty, reason: 'both ways never deletes');
  });

  test('mirroring deletes only what was chosen, and no folder that something stays in', () async {
    write('here', 'keep', 'k');
    for (final n in ['old/a', 'old/b', 'gone/x', 'linked/y']) {
      write('server', n, n);
    }
    Link(p.join(dir.path, 'server', 'linked', 'link')).createSync('/nowhere');
    final c = await compare();
    expect(paths(plan(c, SyncDirection.upload, mirror: true).deletions), [
      'gone',
      'gone/x',
      'linked/y',
      'old',
      'old/a',
      'old/b',
    ]);
    final some = plan(c, SyncDirection.upload, chosen: all(c)..remove('old/b'), mirror: true);
    expect(paths(some.deletions), ['gone', 'gone/x', 'linked/y', 'old/a']);
  }, skip: Platform.isWindows);

  test('ticking a file ticks its folder, and keeping one keeps the folder it is in', () async {
    write('here', 'new/deep/a', 'a');
    write('here', 'new/b', 'b');
    write('server', 'old/deep/c', 'c');
    write('server', 'old/d', 'd');
    final it = plan(await compare(), SyncDirection.upload, mirror: true);
    SyncAction at(String path) => [...it.copies, ...it.deletions].firstWhere((a) => a.path == path);
    var s = it.toggled(it.usual, at('new'), on: false);
    expect(paths(s).where((x) => x.startsWith('new')), isEmpty);
    s = it.toggled(s, at('new/deep/a'), on: true);
    expect(paths(s).where((x) => x.startsWith('new')).toSet(), {'new', 'new/deep', 'new/deep/a'});
    s = it.toggled(s, at('old/deep/c'), on: false);
    expect(paths(s).where((x) => x.startsWith('old')), ['old/d']);
    s = it.toggled(s, at('old'), on: true);
    expect(paths(s).where((x) => x.startsWith('old')).toSet(), {'old', 'old/deep', 'old/deep/c', 'old/d'});
  });

  test('a file chosen without its new folder still gets it', () async {
    write('here', 'new/deep/a', 'a');
    write('here', 'new/b', 'b');
    final it = plan(await compare(), SyncDirection.upload, chosen: {'new/deep/a'});
    expect(paths(it.copies), ['new', 'new/deep', 'new/deep/a']);
  });

  test('names this computer cannot tell apart are reported and never touched', () async {
    write('server', 'Docs/a', 'a');
    write('server', 'docs/b', 'b');
    write('here', 'README', 'r');
    write('server', 'readme', 'other');
    write('here', 'plain', 'p');
    final c = await compare(ignoreCase: true);
    expect(kinds(c), {'plain': DifferenceKind.onlyHere});
    expect({for (final l in c.leftOut) l.path}, {'Docs', 'docs', 'README', 'readme'});
    expect(paths(plan(c, SyncDirection.download, mirror: true).deletions), ['plain']);
    expect(kinds(await compare()).keys, containsAll(['Docs/a', 'docs/b', 'README', 'readme']));
  }, skip: Platform.isWindows || Platform.isMacOS);

  test('whether letter case counts is asked of what is in the folder, not of the way to it', () async {
    // A memory card in a folder tree where case does count.
    Future<bool> card(String a, String b) async {
      for (final path in [a, b]) {
        if (p.dirname(path) != '/mnt/card') throw const FileSystemException('Not there');
      }
      return a.toLowerCase() == b.toLowerCase();
    }

    expect(await ignoresCase('/mnt/card', ['12', 'Photos/a', 'Photos'], identical: card), isTrue);
    write('here', 'Photos/a', 'a');
    expect(await ignoresCase(p.join(dir.path, 'here'), ['Photos', 'Photos/a']), isFalse);
    expect(await ignoresCase(p.join(dir.path, 'server'), []), isFalse);
  }, testOn: 'linux');

  test('unfinished transfers, links and disguised names take no part on either side', () async {
    write('here', '.a.bin.0123456789ab-0.handulink-part', 'half');
    write('server', 'photo\u202Egpj.exe', 'x');
    Link(p.join(dir.path, 'server', 'link')).createSync(dir.path);
    write('here', 'link/secret', 's');
    final c = await compare();
    expect(c.differences, isEmpty, reason: 'also not what is below the name of a link');
    expect(c.leftOut, hasLength(3));
    expect(c.leftOut.firstWhere((l) => l.path == 'link').reason, 'it is a link');
  }, skip: Platform.isWindows);

  test('a folder with too many items, one that is gone and a stop give no comparison', () async {
    for (var i = 0; i < 6; i++) {
      write('server', '$i', '');
    }
    Matcher says(String text) => throwsA(isA<AppException>().having((e) => e.message, 'message', contains(text)));
    await expectLater(compare(maxEntries: 5), says('on the server holds more than 5'));
    expect((await compare(maxEntries: 6)).differences, hasLength(6));
    final stopped = SizeCancellation()..cancel();
    expect(
      await compareFolders(
        local: const LocalFileSource(),
        localRoot: dir.path,
        remote: const LocalFileSource(),
        remoteRoot: dir.path,
        cancellation: stopped,
      ),
      isNull,
    );
    Directory(p.join(dir.path, 'here')).deleteSync();
    await expectLater(compare(), says('on this computer'));
  });

  test('what must be at a destination is stored with the transfer, and garbage allows nothing', () {
    TransferExpectation? back(TransferExpectation? e) =>
        TransferOptions.fromJson(TransferOptions(destination: e).toJson()).destination;
    const file = TransferExpectation.file(size: 3, modified: 9);
    expect(back(file), file);
    expect(back(const TransferExpectation.file(size: 3, modified: null))!.modified, isNull);
    expect(back(const TransferExpectation.nothing())!.isNothing, isTrue);
    expect(back(null), isNull);
    expect(TransferExpectation.fromJson('?')!.isNothing, isTrue);
    expect(const TransferOptions(destination: file).copyWith().destination, file);
  });
}
