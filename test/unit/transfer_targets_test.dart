import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/security/path_guard.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/transfer_conflict.dart';
import 'package:handu_link/features/sftp/transfer_targets.dart';
import 'package:path/path.dart' as p;

/// A folder on Windows that records every path it is asked about.
class _Folder implements FileSource {
  _Folder(this.existing, {this.listing = const []});

  final Set<String> existing;
  final List<FileEntry> listing;
  final asked = <String>[];

  @override
  p.Context get pathContext => p.windows;

  @override
  Future<bool> exists(String path) async {
    asked.add(path);
    return existing.contains(path);
  }

  @override
  Future<List<FileEntry>> list(String path) async => listing;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

FileEntry _remote(String name) => FileEntry(name: name, path: '/srv/$name', isDirectory: false);

/// What someone does who replaces everything that is there.
Future<List<TransferConflictPolicy>> _replaceAll(List<TransferConflict> conflicts) async => [
  for (final _ in conflicts) TransferConflictPolicy.overwrite,
];

void main() {
  const downloads = r'C:\Users\me\Downloads';
  final evil = _remote(r'\\evil.example\share\x.pdf');
  final report = _remote('report.pdf');

  test('a server name that is a network path is refused before anything on this computer is looked at', () async {
    for (final policy in TransferConflictPolicy.values) {
      final folder = _Folder({'$downloads\\report.pdf'});
      final plan = await chooseTransferTargets(
        [evil, _remote('aux.c'), _remote('a:b'), report],
        folder,
        downloads,
        policy: policy,
        namesFromServer: true,
        resolve: _replaceAll,
      );
      expect(folder.asked.where(PathGuard.isNetworkPath), isEmpty, reason: policy.name);
      expect(folder.asked, everyElement(startsWith('$downloads\\')), reason: policy.name);
      expect(plan!.refused, hasLength(3), reason: policy.name);
      expect(plan.refused.first.message, contains('evil.example'));
      // report.pdf is skipped under "skip", as it is taken.
      expect(plan.targets.map((t) => t.$1), everyElement(same(report)), reason: policy.name);
    }
  });

  test('the names are joined to the folder only after they are checked', () async {
    final folder = _Folder({'$downloads\\report.pdf'});
    final plan = await chooseTransferTargets(
      [evil, report],
      folder,
      downloads,
      policy: TransferConflictPolicy.rename,
      namesFromServer: true,
      resolve: _replaceAll,
    );
    expect(plan!.targets, [(report, 'report (1).pdf')]);
    expect(folder.asked, ['$downloads\\report.pdf', '$downloads\\report (1).pdf']);
  });

  test('several refused names are reported together', () async {
    final plan = await chooseTransferTargets(
      [evil, _remote('con.txt')],
      _Folder({}),
      downloads,
      policy: TransferConflictPolicy.ask,
      namesFromServer: true,
      resolve: _replaceAll,
    );
    expect(plan!.targets, isEmpty);
    expect(plan.refusal!.message, 'Not transferred: 2 names from the server cannot be used on this computer.');
    expect(plan.refusal!.hint, contains('con.txt'));
  });

  test('a name of this computer that would leave the folder is refused too', () async {
    // Uploads take names from this computer, which cannot hold such a name;
    // the folder is still never left.
    final folder = _Folder({});
    final plan = await chooseTransferTargets(
      [evil],
      folder,
      downloads,
      policy: TransferConflictPolicy.rename,
      namesFromServer: false,
      resolve: _replaceAll,
    );
    expect(plan!.targets, isEmpty);
    expect(plan.refused, hasLength(1));
    expect(folder.asked, isEmpty);
  });

  test('a folder that is itself on a network share is checked as usual', () async {
    const share = r'\\nas\share';
    final folder = _Folder({'$share\\x.pdf'});
    final plan = await chooseTransferTargets(
      [_remote('x.pdf')],
      folder,
      share,
      policy: TransferConflictPolicy.rename,
      namesFromServer: true,
      resolve: _replaceAll,
    );
    expect(plan!.refused, isEmpty);
    expect(plan.targets.single.$2, 'x (1).pdf');
    expect(folder.asked, ['$share\\x.pdf', '$share\\x (1).pdf']);
  });

  test('the conflict choices are kept', () async {
    final taken = {'$downloads\\report.pdf'};
    final other = _remote('other.txt');
    Future<TransferTargets?> plan(TransferConflictPolicy policy, {bool confirm = true}) => chooseTransferTargets(
      [report, other],
      _Folder(taken),
      downloads,
      policy: policy,
      namesFromServer: true,
      resolve: (conflicts) async {
        expect(conflicts.map((c) => c.name), ['report.pdf']);
        return confirm ? [TransferConflictPolicy.overwrite] : null;
      },
    );

    expect((await plan(TransferConflictPolicy.overwrite))!.targets, [(report, 'report.pdf'), (other, 'other.txt')]);
    final skip = (await plan(TransferConflictPolicy.skip))!;
    expect(skip.targets, [(other, 'other.txt')]);
    expect(skip.skipped, 1);
    expect((await plan(TransferConflictPolicy.ask))!.targets, hasLength(2));
    expect(await plan(TransferConflictPolicy.ask, confirm: false), isNull);
  });

  test('two items of the same name get two names, whatever the choice', () async {
    const a = FileEntry(name: 'Report.pdf', path: '/a/Report.pdf', isDirectory: false);
    for (final policy in TransferConflictPolicy.values) {
      final plan = await chooseTransferTargets(
        [report, a],
        _Folder({'$downloads\\Report (1).pdf'}),
        downloads,
        policy: policy,
        namesFromServer: true,
        resolve: _replaceAll,
      );
      // Windows takes Report.pdf and report.pdf for one file.
      expect(plan!.targets.map((t) => t.$2), ['report.pdf', 'Report (2).pdf'], reason: policy.name);
    }
  });

  test('what depends on each file is left to the transfer', () async {
    for (final policy in [TransferConflictPolicy.newer, TransferConflictPolicy.resume]) {
      final plan = await chooseTransferTargets(
        [report],
        _Folder({'$downloads\\report.pdf'}),
        downloads,
        policy: policy,
        namesFromServer: true,
        resolve: (_) async => fail('nothing to ask'),
      );
      expect((plan!.targets.single.$2, plan.conflictFor(report)), ('report.pdf', policy));
    }
  });

  test('asking shows both files, and each gets what was chosen for it', () async {
    final old = DateTime(2026, 1, 2), now = DateTime(2026, 3, 4);
    FileEntry entry(String name, {bool folder = false}) =>
        FileEntry(name: name, path: '/srv/$name', isDirectory: folder, size: 100, modified: now);
    final [part, photo, notes, site, mixed, free] = [
      entry('part.iso'),
      entry('photo.jpg'),
      entry('notes.txt'),
      entry('site', folder: true),
      entry('mixed'),
      entry('free.txt'),
    ];
    final folder = _Folder(
      {
        for (final n in ['part.iso', 'photo.jpg', 'notes.txt', 'site', 'mixed']) '$downloads\\$n',
      },
      listing: [
        FileEntry(name: 'part.iso', path: '', isDirectory: false, size: 40, modified: old),
        // Windows takes this for the same name.
        FileEntry(name: 'Photo.JPG', path: '', isDirectory: false, size: 100, modified: old),
        const FileEntry(name: 'site', path: '', isDirectory: true),
        const FileEntry(name: 'mixed', path: '', isDirectory: true),
      ],
    );
    late List<TransferConflict> asked;
    final plan = await chooseTransferTargets(
      [part, photo, notes, site, mixed, free],
      folder,
      downloads,
      policy: TransferConflictPolicy.ask,
      namesFromServer: true,
      resolve: (conflicts) async {
        asked = conflicts;
        return [
          TransferConflictPolicy.resume,
          TransferConflictPolicy.skip,
          TransferConflictPolicy.newer,
          TransferConflictPolicy.ask,
          TransferConflictPolicy.rename,
        ];
      },
    );
    expect(asked.map((c) => c.name), ['part.iso', 'photo.jpg', 'notes.txt', 'site', 'mixed']);
    expect((asked[0].existing!.size, asked[0].existing!.modified, asked[0].canContinue), (40, old, true));
    expect((asked[1].existing!.size, asked[1].canContinue), (100, false), reason: 'nothing is missing');
    expect(asked[2].existing, isNull, reason: 'not in the listing: shown as not known');
    expect(asked[3].choices, contains(TransferConflictPolicy.ask));
    expect(asked[4].choices, [
      TransferConflictPolicy.rename,
      TransferConflictPolicy.skip,
    ], reason: 'a file cannot replace a folder');

    expect(plan!.targets.map((t) => t.$2), ['part.iso', 'notes.txt', 'site', 'mixed (1)', 'free.txt']);
    expect(plan.conflictFor(part), TransferConflictPolicy.resume);
    expect(plan.conflictFor(notes), TransferConflictPolicy.newer);
    expect(plan.conflictFor(site), TransferConflictPolicy.ask, reason: 'its files are asked about once known');
    expect(plan.conflictFor(free), TransferConflictPolicy.overwrite);
  });
}
