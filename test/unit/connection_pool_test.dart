import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/connection_settings.dart';
import 'package:handu_link/domain/entities/network_proxy.dart';
import 'package:handu_link/domain/interfaces/repositories.dart';
import 'package:handu_link/features/credentials/credential_vault.dart';
import 'package:handu_link/features/ssh/connection_manager.dart';
import 'package:handu_link/features/ssh/ssh_connection.dart';
import 'package:handu_link/features/ssh/ssh_connector.dart';
import 'package:handu_link/features/ssh/ssh_interaction.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';

import '../support/test_env.dart';

class _FakeConnection extends Fake implements SshConnection {
  _FakeConnection(this.id, this.target);

  @override
  final String id;
  @override
  final SshTarget target;
  @override
  final DateTime connectedAt = DateTime.now();
  final _closed = Completer<AppException?>();
  @override
  int users = 0;

  @override
  void retain() => users++;
  @override
  Future<void> release() async {
    if (--users == 0) await close();
  }

  @override
  bool get isConnected => !_closed.isCompleted;
  @override
  bool get closedByUser => true;
  @override
  String? get historyId => null;
  @override
  Future<AppException?> get closed => _closed.future;
  @override
  Future<void> close() async {
    if (!_closed.isCompleted) _closed.complete(null);
  }
}

/// Records what it was asked to connect to; [gate] holds connections open.
class _RecordingConnector extends Fake implements SshConnector {
  final targets = <SshTarget>[];
  final cancellations = <ConnectCancellation?>[];
  Completer<void>? gate;

  @override
  Future<SshConnection> connect(
    SshTarget target,
    SshInteraction interaction, {
    ConnectCancellation? cancellation,
    ConnectProgress? onProgress,
  }) async {
    targets.add(target);
    cancellations.add(cancellation);
    final id = 'c${targets.length}';
    await gate?.future;
    return _FakeConnection(id, target);
  }
}

class _NoHistory extends Fake implements SessionHistoryRepository {
  @override
  Future<void> finish(String id, DateTime endedAt) async {}
}

class _NoConnections extends Fake implements ConnectionRepository {
  @override
  Future<void> recordConnected(String id, DateTime at) async {}
}

/// The pool: a connection is shared only with targets that go the same way
/// with the same security settings, and never when it forwards the agent.
void main() {
  late _RecordingConnector connector;
  late ConnectionManager manager;
  final ui = ScriptedInteraction();
  final now = DateTime(2026);
  final tor = NetworkProxy(id: 'tor', name: 'Tor', host: '127.0.0.1', port: 9050, createdAt: now, updatedAt: now);

  setUp(() {
    connector = _RecordingConnector();
    manager = ConnectionManager(connector: connector, history: _NoHistory(), connections: _NoConnections());
  });
  tearDown(() => manager.dispose());

  const direct = SshTarget(profileId: 'p', label: 'web', host: 'web.example.com', username: 'u');

  test('the same route is shared', () async {
    final a = await manager.shared(direct, ui);
    final b = await manager.shared(direct, ui);
    expect(identical(a, b), isTrue);
    expect(connector.targets, hasLength(1));
  });

  test('a proxy chosen since the connection opened gets a connection of its own', () async {
    final first = await manager.shared(direct, ui);
    final proxied = await manager.shared(direct.copyWith(proxy: () => tor), ui);
    expect(identical(first, proxied), isFalse);
    expect(connector.targets.last.proxy?.id, 'tor');
    expect(manager.existingFor(direct.copyWith(proxy: () => tor)), same(proxied));
    expect(manager.existingFor(direct), same(first));
  });

  test('a different proxy, jump host proxy or agent key is a different route', () async {
    await manager.shared(direct.copyWith(proxy: () => tor), ui);
    await manager.shared(direct.copyWith(proxy: () => tor.copyWith(port: 9150)), ui);
    await manager.shared(direct.copyWith(agentKeyFingerprint: () => 'SHA256:a'), ui);
    final jump = const SshTarget(label: 'j', host: 'j.example.com', username: 'u');
    await manager.shared(direct.copyWith(jumpChain: [jump]), ui);
    await manager.shared(direct.copyWith(jumpChain: [jump.copyWith(proxy: () => tor)]), ui);
    expect(connector.targets, hasLength(5));
  });

  test('concurrent callers share one attempt only for the same route', () async {
    connector.gate = Completer<void>();
    final a = manager.shared(direct, ui);
    final b = manager.shared(direct, ui);
    final c = manager.shared(direct.copyWith(proxy: () => tor), ui);
    connector.gate!.complete();
    final (ca, cb, cc) = await (a, b, c).wait;
    expect(identical(ca, cb), isTrue);
    expect(identical(ca, cc), isFalse);
    expect(connector.targets, hasLength(2));
  });

  test('one caller giving up leaves the attempt to the others', () async {
    connector.gate = Completer<void>();
    final gaveUp = ConnectCancellation();
    final a = manager.shared(direct, ui, cancellation: gaveUp);
    final b = manager.shared(direct, ui, cancellation: ConnectCancellation());
    final failed = expectLater(a, throwsA(isA<AppException>().having((e) => e.kind, 'kind', FailureKind.cancelled)));
    gaveUp.cancel();
    await failed;
    expect(connector.cancellations.single!.isCancelled, isFalse);
    connector.gate!.complete();
    expect((await b).isConnected, isTrue);
  });

  test('with nobody waiting the attempt ends, and the next caller begins a new one', () async {
    connector.gate = Completer<void>();
    final gaveUp = ConnectCancellation();
    final a = manager.shared(direct, ui, cancellation: gaveUp);
    final failed = expectLater(a, throwsA(isA<AppException>()));
    gaveUp.cancel();
    await failed;
    expect(connector.cancellations.single!.isCancelled, isTrue, reason: 'or it would still ask for a password');
    final b = manager.shared(direct, ui);
    expect(connector.targets, hasLength(2));
    connector.gate!.complete();
    final kept = await b;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(manager.active, [same(kept)], reason: 'one that opened all the same is closed');
  });

  test('a terminal with agent forwarding is never shared', () async {
    final forwarding = direct.copyWith(agentForwarding: AgentForwarding.on);
    final terminal = await manager.connect(forwarding, ui);
    expect(connector.targets.single.agentForwarding, AgentForwarding.on);

    // SFTP, forwards and the monitor connect without forwarding, on a
    // connection of their own.
    final sftp = await manager.shared(forwarding, ui);
    expect(identical(sftp, terminal), isFalse);
    expect(connector.targets.last.agentForwarding, AgentForwarding.off);
    expect(manager.existingFor(forwarding), isNull);

    // And those shared connections are reused among themselves.
    expect(identical(await manager.shared(forwarding, ui), sftp), isTrue);
    expect(connector.targets, hasLength(2));
  });

  test('environment variables stay with the terminal that sends them', () async {
    final withEnv = direct.copyWith(
      envVars: [SshEnvVar(const ConnectionEnvVar(id: 'v', name: 'LANG', value: 'C'), SecretScope.connection('p'))],
    );
    final terminal = await manager.connect(withEnv, ui);
    final shared = await manager.shared(withEnv, ui);
    expect(identical(shared, terminal), isFalse);
    expect(connector.targets.last.envVars, isEmpty);
    // A plain terminal's connection is reused for SFTP as before.
    final plain = await manager.connect(direct, ui);
    expect(identical(await manager.shared(withEnv, ui), shared), isTrue);
    expect(manager.existingFor(direct), anyOf(same(plain), same(shared)));
  });
}
