import 'dart:async';

import '../../core/logging/app_logger.dart';
import '../../domain/entities/entities.dart';
import '../../domain/interfaces/repositories.dart';
import 'transfer_job.dart';
import 'transfer_task.dart';

/// Keeps the stored transfers up to date without writing for every chunk:
/// what changed is collected and written together, a second later at most,
/// and at once when it matters. Writes happen in the order they were asked
/// for. A database that fails is logged; transfers go on without it.
class TransferStore {
  TransferStore(this._repository, {this.interval = const Duration(seconds: 1)});

  final TransferRepository? _repository;
  final Duration interval;

  final _stored = <String>{};
  final _tasks = <TransferTask>{};
  final _files = <TransferTask, Set<TransferFile>>{};
  Timer? _timer;
  Future<void> _last = Future.value();
  bool _closed = false;

  Future<void> _write(String what, Future<void> Function(TransferRepository r) body) {
    final repository = _repository;
    if (repository == null || _closed) return Future.value();
    return _last = _last.then((_) async {
      if (_closed) return;
      try {
        await body(repository);
      } on Object catch (e) {
        transferLog.warn('Could not store transfers', error: e, context: {'step': what});
      }
    });
  }

  Future<List<TransferTask>> load() async {
    final repository = _repository;
    if (repository == null) return const [];
    final records = await repository.getAll();
    _stored.addAll(records.map((r) => r.id));
    return records.map(TransferTask.fromRecord).toList();
  }

  Future<List<TransferFile>> loadFiles(TransferTask task) async {
    await flush();
    return await _repository?.files(task.id) ?? [];
  }

  void add(TransferTask task) {
    _stored.add(task.id);
    unawaited(_write('add', (r) => r.insert(task.toRecord())));
  }

  /// Notes that [task], and [file] in it, changed.
  void touch(TransferTask task, [TransferFile? file]) {
    if (_repository == null || _closed || !_stored.contains(task.id)) return;
    task.updatedAt = DateTime.now();
    _tasks.add(task);
    if (file != null) (_files[task] ??= Set.identity()).add(file);
    _timer ??= Timer(interval, () => unawaited(flush()));
  }

  /// Writes everything that changed; done when it is stored.
  Future<void> flush() {
    _timer?.cancel();
    _timer = null;
    if (_tasks.isEmpty) return _last;
    final tasks = _tasks.toList();
    final files = {for (final MapEntry(:key, :value) in _files.entries) key.id: value.toList()};
    _tasks.clear();
    _files.clear();
    return _write('save', (r) => r.save(tasks.map((t) => t.toRecord()).toList(), files));
  }

  Future<void> addFiles(TransferTask task, List<TransferFile> files) =>
      files.isEmpty ? _last : _write('add files', (r) => r.addFiles(task.id, files));

  Future<void> clearFiles(TransferTask task) {
    _files.remove(task);
    return _write('clear files', (r) => r.clearFiles(task.id));
  }

  void remove(Iterable<TransferTask> tasks) {
    final ids = tasks.map((t) => t.id).where(_stored.remove).toList();
    for (final t in tasks) {
      _tasks.remove(t);
      _files.remove(t);
    }
    if (ids.isNotEmpty) unawaited(_write('remove', (r) => r.delete(ids)));
  }

  void close() {
    _closed = true;
    _timer?.cancel();
  }
}
