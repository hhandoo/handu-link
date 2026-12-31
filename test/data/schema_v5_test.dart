import 'package:drift/drift.dart' show Variable;
import 'package:drift_dev/api/migrations_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/data/database/app_database.dart';
import 'package:handu_link/data/repositories/drift_repositories.dart';
import 'package:handu_link/data/repositories/drift_transfer_repository.dart';
import 'package:handu_link/domain/entities/entities.dart';

import '../support/test_env.dart';
import 'generated/schema.dart';

/// Schema v5: transfers and their files. The upgrade from every version
/// leaves what is there alone, and the repository reads back what it wrote.
void main() {
  final at = DateTime(2026, 1, 2, 3, 4, 5);
  const t = 1767225600; // 2026-01-01, seconds as Drift stores them

  TransferServer server({String? ssh, String? sftp}) => TransferServer(
    connectionId: ssh,
    sftpConnectionId: sftp,
    label: 'web',
    host: 'web.lan',
    port: 2222,
    username: 'deploy',
    hostKey: 'SHA256:abc',
  );

  TransferRecord record(
    String id, {
    TransferServer? on,
    TransferStatus status = TransferStatus.running,
    int position = 1,
    int transferred = 0,
  }) => TransferRecord(
    id: id,
    direction: TransferDirection.download,
    isDirectory: true,
    localPath: '/home/me/photos',
    remotePath: '/srv/photos',
    status: status,
    server: on ?? server(),
    position: position,
    priority: TransferPriority.high,
    totalBytes: 10 << 30,
    transferredBytes: transferred,
    filesTotal: 3,
    filesDone: 1,
    filesSkipped: 2,
    planned: true,
    options: const TransferOptions(
      conflict: TransferConflictPolicy.newer,
      preserveTimestamps: false,
      preservePermissions: true,
      verifyChecksum: true,
    ),
    verification: TransferVerification.size,
    note: 'a note',
    retryCount: 4,
    active: const Duration(milliseconds: 1234),
    failureKind: TransferFailureKind.noSpace,
    failureMessage: 'No space',
    failureDetail: 'errno 28',
    discardPending: true,
    createdAt: at,
    startedAt: at,
    updatedAt: at,
  );

  for (final from in [1, 2, 3, 4]) {
    test('the upgrade from v$from keeps connections and adds empty transfers', () async {
      final schema = await SchemaVerifier(GeneratedHelper()).schemaAt(from);
      schema.rawDatabase.execute('''
        INSERT INTO connections (id, name, host, username, auth_method, created_at, updated_at)
          VALUES ('srv', 'web-1', 'web-1.lan', 'deploy', 'password', $t, $t);
      ''');
      final db = AppDatabase(schema.newConnection());
      addTearDown(db.close);
      expect((await DriftConnectionRepository(db).getById('srv'))!.host, 'web-1.lan');
      final transfers = DriftTransferRepository(db);
      expect(await transfers.getAll(), isEmpty);
      await transfers.insert(record('a', on: server(ssh: 'srv')));
      expect((await transfers.getAll()).single.server.connectionId, 'srv');
      expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);
    });
  }

  group('the repository', () {
    late TestEnv env;
    late DriftTransferRepository transfers;
    setUp(() {
      env = TestEnv();
      transfers = DriftTransferRepository(env.db);
    });
    tearDown(() => env.dispose());

    Future<void> connection(String id) => env.connections.upsert(
      ConnectionProfile(id: id, name: id, host: 'web.lan', username: 'deploy', createdAt: at, updatedAt: at),
    );

    test('reads back every field', () async {
      await connection('c');
      await transfers.insert(record('b', position: 2, on: server(ssh: 'c')));
      await transfers.insert(record('a'));
      final all = await transfers.getAll();
      expect(all.map((r) => r.id), ['a', 'b'], reason: 'in queue order');
      final r = all.last;
      expect((r.direction, r.isDirectory, r.status), (TransferDirection.download, true, TransferStatus.running));
      expect((r.localPath, r.remotePath), ('/home/me/photos', '/srv/photos'));
      expect((r.server.connectionId, r.server.label, r.server.address), ('c', 'web', 'deploy@web.lan:2222'));
      expect(r.server.hostKey, 'SHA256:abc');
      expect((r.priority, r.totalBytes, r.filesTotal, r.filesDone), (TransferPriority.high, 10 << 30, 3, 1));
      expect((r.filesSkipped, r.planned, r.note, r.retryCount), (2, true, 'a note', 4));
      expect((r.options.conflict, r.options.preserveTimestamps), (TransferConflictPolicy.newer, false));
      expect((r.options.preservePermissions, r.options.verifyChecksum), (true, true));
      expect((r.verification, r.active.inMilliseconds), (TransferVerification.size, 1234));
      expect((r.failureKind, r.failureMessage), (TransferFailureKind.noSpace, 'No space'));
      expect((r.failureDetail, r.discardPending, r.removed), ('errno 28', true, false));
      expect((r.createdAt, r.startedAt, r.finishedAt), (at, at, null));
    });

    test('stores changes of transfers and files together, and files go with their transfer', () async {
      await transfers.insert(record('a'));
      final f = TransferFile(seq: 1, path: 'x/y.bin', size: 5 << 30, modified: t);
      await transfers.addFiles('a', [TransferFile(seq: 0, path: 'x', isDirectory: true, mode: 0x1C0), f]);
      f
        ..status = TransferFileStatus.active
        ..mode = 0x1A4
        ..transferred = 3 << 30
        ..synced = 2 << 30
        ..replaces = true
        ..targetName = 'y (1).bin'
        ..appendFrom = 7
        ..inPlace = true
        ..note = 'n';
      await transfers.save(
        [record('a', status: TransferStatus.paused, transferred: 3 << 30), record('gone')],
        {
          'a': [f],
          'gone': [f],
        },
      );
      expect((await transfers.getAll()).single.status, TransferStatus.paused);
      final files = await transfers.files('a');
      expect((files[0].path, files[0].isDirectory, files[0].mode), ('x', true, 0x1C0));
      final got = files[1];
      expect((got.path, got.size, got.modified, got.mode), ('x/y.bin', 5 << 30, t, 0x1A4));
      expect((got.status, got.transferred, got.synced), (TransferFileStatus.active, 3 << 30, 2 << 30));
      expect((got.replaces, got.targetName, got.appendFrom, got.inPlace, got.note), (true, 'y (1).bin', 7, true, 'n'));

      await transfers.delete(['a']);
      final left = await env.db
          .customSelect(
            'SELECT count(*) AS n FROM transfer_files WHERE transfer_id = ?',
            variables: [const Variable('a')],
          )
          .getSingle();
      expect(left.read<int>('n'), 0);
    });

    test('a deleted connection leaves its transfers, without it', () async {
      await connection('c');
      await transfers.insert(record('a', on: server(ssh: 'c')));
      await env.connections.delete('c');
      // The queue still thinks it is there when it stores its progress.
      await transfers.save([record('a', on: server(ssh: 'c'))], const {});
      expect((await transfers.getAll()).single.server.connectionId, isNull);
      // One added by a session that outlived its record.
      await transfers.insert(record('b', on: server(ssh: 'c')));
      expect((await transfers.getAll()).length, 2);
    });

    test('what a newer version wrote never replaces or runs anything by itself', () async {
      await transfers.insert(record('a'));
      await env.db.customStatement(
        "UPDATE transfers SET status = 'teleporting', options = '{\"conflict\":\"merge\"}', failure_kind = 'x'",
      );
      final r = (await transfers.getAll()).single;
      expect(r.status, TransferStatus.interrupted);
      expect(r.options.conflict, TransferConflictPolicy.ask);
      expect(r.failureKind, TransferFailureKind.unknown);
    });
  });
}
