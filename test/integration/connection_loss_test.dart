@Tags(['integration'])
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/ssh/ssh_connection.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';

import '../support/freezable_link.dart';
import '../support/test_env.dart';
import '../support/test_sshd.dart';

/// Servers that stop answering while the connection looks open.
void main() {
  if (!TestSshd.available) {
    test('connection loss', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }

  late TestSshd sshd;
  late TestEnv env;
  late String keyId;

  setUp(() async {
    sshd = await TestSshd.start();
    env = TestEnv();
    keyId = (await env.vault.importKey(label: 'k', privatePem: await sshd.createClientKey('loss'))).id;
  });
  tearDown(() async {
    sshd.thaw();
    await env.dispose();
    await sshd.dispose();
  });

  SshTarget target({Duration? keepAlive, int? port, List<SshTarget> jumps = const []}) => SshTarget(
    profileId: null,
    label: 'test',
    host: '127.0.0.1',
    port: port ?? sshd.port,
    username: sshd.user,
    authMethod: AuthMethod.publicKey,
    keyId: keyId,
    keepAlive: keepAlive,
    jumpChain: jumps,
  );

  Future<void> expectLost(SshConnection c) async {
    final failure = await c.closed.timeout(const Duration(seconds: 6));
    expect(failure?.kind, FailureKind.disconnected);
    expect(failure?.message, contains('stopped answering'));
    expect(c.closedByUser, isFalse);
    expect(c.isConnected, isFalse);
  }

  test('a server that stopped answering is reported as lost', () async {
    final c = await env.manager.connect(target(keepAlive: const Duration(milliseconds: 400)), ScriptedInteraction());
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(c.isConnected, isTrue, reason: 'it answers');
    expect(c.latency, isNotNull);
    await sshd.freeze();
    await expectLost(c);
    expect(env.manager.active, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final lost = (await env.activity.query(const ActivityFilter())).where((e) => e.action == 'connection_lost');
    expect(lost, hasLength(1));
  });

  test('so is one behind a jump host whose network went away', () async {
    final link = await FreezableLink.start(sshd.port);
    addTearDown(link.close);
    final hop = target(port: link.port);
    final c = await env.connector.connect(
      target(keepAlive: const Duration(milliseconds: 400), jumps: [hop]),
      ScriptedInteraction(),
    );
    link.frozen = true;
    await expectLost(c);
  });

  test('a pause shorter than three keep-alives is survived', () async {
    final c = await env.connector.connect(target(keepAlive: const Duration(milliseconds: 1000)), ScriptedInteraction());
    await sshd.freeze();
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    sshd.thaw();
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(c.isConnected, isTrue);
    expect((await c.run('echo back')).trim(), 'back');
    await c.close();
  });

  test('with keep-alive off a quiet server is left alone', () async {
    final c = await env.connector.connect(target(keepAlive: Duration.zero), ScriptedInteraction());
    await _soon(() => c.latency != null);
    await sshd.freeze();
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(c.isConnected, isTrue);
    sshd.thaw();
    expect((await c.run('echo back')).trim(), 'back');
    await c.close();
  });

  test('a connection that is closing is not handed out again', () async {
    final t = SshTarget(
      profileId: null,
      label: 'test',
      host: '127.0.0.1',
      port: sshd.port,
      username: sshd.user,
      authMethod: AuthMethod.publicKey,
      keyId: keyId,
      keepAlive: null,
    );
    final c = await env.manager.shared(t, ScriptedInteraction());
    expect(env.manager.existingFor(t), same(c));
    // SFTP is open, so closing takes a moment.
    await (await c.sftp()).absolute('.');
    final closing = c.close();
    expect(env.manager.existingFor(t), isNull);
    expect(() => c.sftp(), throwsA(isA<AppException>()));
    await closing;
    expect(await c.closed, isNull);
  });
}

Future<void> _soon(bool Function() condition) async {
  for (var i = 0; !condition(); i++) {
    if (i > 100) throw TimeoutException('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
