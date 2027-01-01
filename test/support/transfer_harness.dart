import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/data/database/app_database.dart';
import 'package:handu_link/data/secure/secure_secret_store.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/transfer_partial.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/ssh/ssh_connection.dart';
import 'package:handu_link/features/terminal/workspace_controller.dart' show sshInteractionProvider;
import 'package:path/path.dart' as p;

import 'cuttable_relay.dart';
import 'test_env.dart';
import 'test_sshd.dart';

/// One run of the app as far as transfers are concerned: the providers of
/// the app itself over a database file, which the next run opens again.
class TransferApp {
  TransferApp._(this.container, this.db, this.interaction);

  final ProviderContainer container;
  final AppDatabase db;
  final ScriptedInteraction interaction;

  TransferQueue get queue => container.read(transferQueueProvider);

  static TransferApp start(File file, MemorySecretStore secrets, AppSettings settings) {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final db = AppDatabase(NativeDatabase(file));
    final interaction = ScriptedInteraction();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        secretStoreProvider.overrideWithValue(secrets),
        sshInteractionProvider.overrideWithValue(interaction),
        initialSettingsProvider.overrideWithValue(settings),
      ],
    );
    container.listen(transferQueueProvider, (_, _) {});
    return TransferApp._(container, db, interaction);
  }

  Future<SshConnection> connect() async {
    final profile = (await container.read(connectionRepositoryProvider).getAll()).single;
    final target = await container.read(targetResolverProvider).resolve(profile, container.read(settingsProvider));
    return container.read(connectionManagerProvider).connect(target.withoutSessionOptions(), interaction);
  }

  /// Ends like a crash: nothing is stored that was not stored already.
  Future<void> crash() async {
    final manager = container.read(connectionManagerProvider);
    container.dispose();
    await db.close();
    await manager.shutdownAll();
  }

  /// Ends as the app does when its window is closed.
  Future<void> quit() async {
    await queue.shutdown();
    await crash();
  }
}

/// A real server behind a [CuttableRelay], a saved connection to it, and two
/// folders.
class TransferLab {
  TransferLab._(this.sshd, this.relay, this.dir, this._secrets, this.settings);

  final TestSshd sshd;
  final CuttableRelay relay;
  final Directory dir;
  final MemorySecretStore _secrets;
  AppSettings settings;
  late TransferApp app;

  static const quick = AppSettings(transferReconnectDelaySeconds: 1);

  static Future<TransferLab> start(TestSshd sshd, {AppSettings settings = quick}) async {
    final dir = await Directory.systemTemp.createTemp('transfer-lab-');
    Directory(p.join(dir.path, 'remote')).createSync();
    Directory(p.join(dir.path, 'local')).createSync();
    final lab = TransferLab._(sshd, await CuttableRelay.start(sshd.port), dir, MemorySecretStore(), settings);
    lab.launch();
    final pem = await sshd.createClientKey('lab_${DateTime.now().microsecondsSinceEpoch}');
    final key = await lab.app.container.read(credentialVaultProvider).importKey(label: 'k', privatePem: pem);
    final now = DateTime.now();
    await lab.app.container
        .read(connectionRepositoryProvider)
        .upsert(
          ConnectionProfile(
            id: 'lab',
            name: 'lab',
            host: '127.0.0.1',
            port: lab.relay.port,
            username: sshd.user,
            authMethod: AuthMethod.publicKey,
            keyId: key.id,
            createdAt: now,
            updatedAt: now,
          ),
        );
    return lab;
  }

  void launch() => app = TransferApp.start(File(p.join(dir.path, 'app.sqlite')), _secrets, settings);

  Future<void> dispose() async {
    await app.crash();
    await relay.close();
    await dir.delete(recursive: true);
  }

  TransferQueue get queue => app.queue;

  String r(String name) => p.join(dir.path, 'remote', name);
  String l(String name) => p.join(dir.path, 'local', name);

  /// The partial files below the folder at [path].
  static List<File> partials(String path) => [
    for (final e in Directory(path).listSync(recursive: true, followLinks: false))
      if (e is File && TransferPartial.isPartial(p.basename(e.path))) e,
  ];

  List<File> get localPartials => partials(l(''));
  List<File> get remotePartials => partials(r(''));

  TransferTask download(String name, SshConnection on, {bool dir = false, TransferOptions? options}) => queue.enqueue(
    direction: TransferDirection.download,
    localPath: l(name),
    remotePath: r(name),
    isDirectory: dir,
    connection: on,
    options: options,
  );

  TransferTask upload(String name, SshConnection on, {bool dir = false, TransferOptions? options}) => queue.enqueue(
    direction: TransferDirection.upload,
    localPath: l(name),
    remotePath: r(name),
    isDirectory: dir,
    connection: on,
    options: options,
  );
}

final _random = Random(42);

/// [size] random bytes, so that no two places in a file look alike.
Uint8List randomBytes(int size) {
  final out = Uint8List(size);
  final words = Uint32List.view(out.buffer, 0, size ~/ 4);
  for (var i = 0; i < words.length; i++) {
    words[i] = _random.nextInt(1 << 32);
  }
  for (var i = words.length * 4; i < size; i++) {
    out[i] = _random.nextInt(256);
  }
  return out;
}

/// Writes a random file and returns its SHA-256.
String writeRandom(String path, int size) {
  final bytes = randomBytes(size);
  File(path)
    ..parent.createSync(recursive: true)
    ..writeAsBytesSync(bytes);
  return sha256.convert(bytes).toString();
}

String sha(String path) => sha256.convert(File(path).readAsBytesSync()).toString();

int modeOf(String path) => FileStat.statSync(path).mode & 0x1FF;

void chmod(String path, String mode) => expect(Process.runSync('chmod', [mode, path]).exitCode, 0);

Future<void> waitFor(
  bool Function() condition, {
  // Only ends a test that hangs: 240 MB take most of a minute on a busy machine.
  Duration timeout = const Duration(seconds: 90),
  String Function()? describe,
}) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > timeout) fail('Timed out${describe == null ? '' : ': ${describe()}'}');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Waits until [task] is over and checks that it completed.
Future<void> expectCompleted(TransferTask task) async {
  await waitFor(() => task.isFinished, describe: () => '${task.status} ${task.phase} ${task.error}');
  expect(task.status, TransferStatus.completed, reason: '${task.error} (${task.failure?.detail})');
}
