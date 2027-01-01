import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';

import '../../domain/entities/entities.dart';
import '../../domain/interfaces/repositories.dart';
import '../database/app_database.dart';

class DriftTransferRepository implements TransferRepository {
  DriftTransferRepository(this._db);
  final AppDatabase _db;

  @override
  Future<List<TransferRecord>> getAll() async {
    final rows = await (_db.select(_db.transfers)..orderBy([(t) => OrderingTerm.asc(t.position)])).get();
    return rows.map(_map).toList();
  }

  @override
  Future<void> insert(TransferRecord r) async {
    final row = _companion(r).copyWith(
      id: Value(r.id),
      direction: Value(r.direction.name),
      isDirectory: Value(r.isDirectory),
      localPath: Value(r.localPath),
      remotePath: Value(r.remotePath),
      connectionId: Value(r.server.connectionId),
      sftpConnectionId: Value(r.server.sftpConnectionId),
      serverLabel: Value(r.server.label),
      createdAt: Value(r.createdAt),
    );
    try {
      await _db.into(_db.transfers).insert(row);
    } on Object {
      // The saved connection was deleted while its session is still open, and
      // the foreign key refuses the row. The transfer is kept without it.
      if (!r.server.isSaved) rethrow;
      await _db
          .into(_db.transfers)
          .insert(row.copyWith(connectionId: const Value(null), sftpConnectionId: const Value(null)));
    }
  }

  @override
  Future<void> save(Iterable<TransferRecord> records, Map<String, Iterable<TransferFile>> files) => _db.transaction(
    () async {
      final gone = <String>{};
      for (final r in records) {
        // The saved connection is left as stored: the database clears it
        // when the connection is deleted.
        final n = await (_db.update(_db.transfers)..where((t) => t.id.equals(r.id))).write(_companion(r));
        if (n == 0) gone.add(r.id);
      }
      await _db.batch((b) {
        for (final MapEntry(key: id, value: list) in files.entries) {
          if (gone.contains(id)) continue;
          for (final f in list) {
            b.update(_db.transferFiles, _fileCompanion(f), where: (t) => t.transferId.equals(id) & t.seq.equals(f.seq));
          }
        }
      });
    },
  );

  @override
  Future<List<TransferFile>> files(String transferId) async {
    final rows =
        await (_db.select(_db.transferFiles)
              ..where((t) => t.transferId.equals(transferId))
              ..orderBy([(t) => OrderingTerm.asc(t.seq)]))
            .get();
    return [
      for (final r in rows)
        TransferFile(
          seq: r.seq,
          path: r.path,
          isDirectory: r.isDirectory,
          status: TransferFileStatus.parse(r.status),
          size: r.size,
          modified: r.modified,
          mode: r.mode,
          transferred: r.transferred,
          synced: r.synced,
          replaces: r.replaces,
          targetName: r.targetName,
          appendFrom: r.appendFrom,
          inPlace: r.inPlace,
          note: r.note,
        ),
    ];
  }

  @override
  Future<void> addFiles(String transferId, Iterable<TransferFile> files) {
    // The caller's list may change while this waits.
    final all = files.toList();
    return _db.transaction(() async {
      // In parts: preparing a folder of 50,000 files at once stops the app for
      // a moment that is seen.
      for (final part in all.slices(1000)) {
        await _db.batch(
          (b) => b.insertAll(_db.transferFiles, [
            for (final f in part)
              _fileCompanion(f).copyWith(
                transferId: Value(transferId),
                seq: Value(f.seq),
                path: Value(f.path),
                isDirectory: Value(f.isDirectory),
              ),
          ]),
        );
      }
    });
  }

  @override
  Future<void> clearFiles(String transferId) =>
      (_db.delete(_db.transferFiles)..where((t) => t.transferId.equals(transferId))).go();

  @override
  Future<void> delete(Iterable<String> ids) async {
    // Their files go with them (on delete cascade).
    await (_db.delete(_db.transfers)..where((t) => t.id.isIn(ids))).go();
  }

  static TransferRecord _map(TransferRow r) {
    final j = _json(r.options);
    return TransferRecord(
      id: r.id,
      direction: TransferDirection.parse(r.direction),
      isDirectory: r.isDirectory,
      localPath: r.localPath,
      remotePath: r.remotePath,
      status: TransferStatus.parse(r.status),
      server: TransferServer(
        connectionId: r.connectionId,
        sftpConnectionId: r.sftpConnectionId,
        label: r.serverLabel,
        host: r.host,
        port: r.port,
        username: r.username,
        hostKey: r.hostKey,
      ),
      position: r.position,
      priority: TransferPriority.parse(r.priority),
      totalBytes: r.totalBytes,
      transferredBytes: r.transferredBytes,
      filesTotal: r.filesTotal,
      filesDone: r.filesDone,
      filesSkipped: (j['skipped'] as num?)?.toInt() ?? 0,
      planned: r.planned,
      options: TransferOptions.fromJson(j),
      verification: TransferVerification.parse(j['verification'] as String?),
      note: j['note'] as String?,
      retryCount: r.retryCount,
      active: Duration(milliseconds: r.activeMs),
      failureKind: TransferFailureKind.parse(r.failureKind),
      failureMessage: r.failureMessage,
      failureDetail: r.failureDetail,
      discardPending: r.discardPending,
      removed: j['removed'] == true,
      createdAt: r.createdAt,
      startedAt: r.startedAt,
      updatedAt: r.updatedAt,
      finishedAt: r.finishedAt,
    );
  }

  static Map<String, Object?> _json(String raw) {
    try {
      return jsonDecode(raw) as Map<String, Object?>;
    } on Object {
      return const {};
    }
  }

  /// What can change after a transfer was stored.
  static TransfersCompanion _companion(TransferRecord r) => TransfersCompanion(
    status: Value(r.status.name),
    host: Value(r.server.host),
    port: Value(r.server.port),
    username: Value(r.server.username),
    hostKey: Value(r.server.hostKey),
    position: Value(r.position),
    priority: Value(r.priority.value),
    totalBytes: Value(r.totalBytes),
    transferredBytes: Value(r.transferredBytes),
    filesTotal: Value(r.filesTotal),
    filesDone: Value(r.filesDone),
    planned: Value(r.planned),
    options: Value(
      jsonEncode({
        ...r.options.toJson(),
        if (r.filesSkipped > 0) 'skipped': r.filesSkipped,
        if (r.verification != TransferVerification.none) 'verification': r.verification.name,
        if (r.note != null) 'note': r.note,
        if (r.removed) 'removed': true,
      }),
    ),
    retryCount: Value(r.retryCount),
    activeMs: Value(r.active.inMilliseconds),
    failureKind: Value(r.failureKind?.name),
    failureMessage: Value(r.failureMessage),
    failureDetail: Value(r.failureDetail),
    discardPending: Value(r.discardPending),
    startedAt: Value(r.startedAt),
    updatedAt: Value(r.updatedAt),
    finishedAt: Value(r.finishedAt),
  );

  static TransferFilesCompanion _fileCompanion(TransferFile f) => TransferFilesCompanion(
    status: Value(f.status.name),
    size: Value(f.size),
    modified: Value(f.modified),
    mode: Value(f.mode),
    transferred: Value(f.transferred),
    synced: Value(f.synced),
    replaces: Value(f.replaces),
    targetName: Value(f.targetName),
    appendFrom: Value(f.appendFrom),
    inPlace: Value(f.inPlace),
    note: Value(f.note),
  );
}
