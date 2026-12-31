import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/data/secure/secure_secret_store.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/domain/services/ssh_key_codec.dart';
import 'package:handu_link/features/credentials/credential_vault.dart';
import 'package:handu_link/features/ssh/saved_password_linker.dart';
import 'package:handu_link/features/ssh/ssh_connector.dart';
import 'package:handu_link/features/ssh/ssh_interaction.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';

import '../support/fake_auth_server.dart';
import '../support/test_env.dart';

/// Signing in, message by message, against a scripted server.
void main() {
  late FakeAuthServer server;
  late TestEnv env;
  late SshConnector connector;
  late String keyId;

  SshConnector connectorWith(CredentialVault vault) => SshConnector(
    vault: vault,
    verifier: env.verifier,
    history: env.history,
    keys: env.keys,
    passwordLinker: SavedPasswordLinker(connections: env.connections, sftpProfiles: env.sftpProfiles),
  );

  setUp(() async {
    server = await FakeAuthServer.start();
    env = TestEnv();
    connector = connectorWith(env.vault);
    keyId = (await env.vault.generateKey(label: 'k', algorithm: KeyAlgorithmChoice.ed25519)).id;
  });
  tearDown(() async {
    await server.close();
    await env.dispose();
  });

  SshTarget target({
    AuthMethod auth = AuthMethod.password,
    String? credentialId,
    String? profileId,
    String? sftpProfileId,
  }) => SshTarget(
    profileId: profileId,
    sftpProfileId: sftpProfileId,
    label: 'server',
    host: '127.0.0.1',
    port: server.port,
    username: 'ann',
    authMethod: auth,
    credentialId: credentialId,
    keyId: auth == AuthMethod.publicKey ? keyId : null,
    connectTimeout: const Duration(seconds: 10),
    keepAlive: null,
  );

  Future<void> signIn(SshTarget t, _Answers ui, {SshConnector? using}) async =>
      (await (using ?? connector).connect(t, ui)).close();

  Matcher failure(FailureKind kind) => throwsA(isA<AppException>().having((e) => e.kind, 'kind', kind));

  group('a key and then', () {
    test('a code: the prompt is shown and its answer sent', () async {
      server
        ..steps = [
          {'publickey'},
          {'keyboard-interactive'},
        ]
        ..questions = [(prompt: 'Verification code: ', answer: '123456', echo: false)];
      final ui = _Answers(prompts: ['123456']);
      await signIn(target(auth: AuthMethod.publicKey), ui);
      expect(ui.prompted, ['Verification code: ']);
      expect(ui.passwordRequests, 0);
      expect(server.events, ['publickey', 'keyboard-interactive', 'answer:123456']);
    });

    test('a password: it is asked for, and cannot be saved', () async {
      server.steps = [
        {'publickey'},
        {'password'},
      ];
      final ui = _Answers(passwords: ['right'], rememberSecrets: true);
      await signIn(target(auth: AuthMethod.publicKey, profileId: 'p'), ui);
      expect(ui.asked.single.canSave, isFalse);
      expect(ui.asked.single.note, contains('accepted the key'));
      expect(await env.credentials.getAll(), isEmpty);
    });

    test('a mistyped code is asked for again', () async {
      server
        ..steps = [
          {'publickey'},
          {'keyboard-interactive'},
        ]
        ..questions = [(prompt: 'Code: ', answer: '2', echo: true)];
      await signIn(target(auth: AuthMethod.publicKey), _Answers(prompts: ['1', '2']));
      expect(server.connections, 2);
    });
  });

  test('a refused key does not fall back to asking for a password', () async {
    server
      ..acceptKey = false
      ..steps = [
        {'publickey', 'password', 'keyboard-interactive'},
      ]
      ..questions = [(prompt: 'Password: ', answer: 'right', echo: false)];
    final ui = _Answers(passwords: ['right'], prompts: ['right']);
    await expectLater(signIn(target(auth: AuthMethod.publicKey), ui), failure(FailureKind.authentication));
    expect(ui.passwordRequests, 0);
    expect(ui.prompted, isEmpty);
    expect(server.events, isEmpty, reason: 'nothing else was even tried');
  });

  group('the saved password', () {
    late String saved;
    setUp(() async => saved = (await env.vault.savePassword(label: 's', password: 'right')).id);

    test('is never sent as a one-time password', () async {
      server
        ..steps = [
          {'keyboard-interactive'},
        ]
        ..questions = [(prompt: 'One-time password (OATH) for ann: ', answer: '99', echo: false)];
      final ui = _Answers(prompts: ['99']);
      await signIn(target(credentialId: saved), ui);
      expect(server.events, ['keyboard-interactive', 'answer:99']);
    });

    test('answers its prompt, and the code after it is asked for', () async {
      server
        ..steps = [
          {'keyboard-interactive'},
        ]
        ..questions = [
          (prompt: "ann@host's password: ", answer: 'right', echo: false),
          (prompt: 'Password: ', answer: '7', echo: false),
        ];
      final ui = _Answers(prompts: ['7']);
      await signIn(target(credentialId: saved), ui);
      expect(ui.passwordRequests, 0, reason: 'the server has no password method; that it turned one away says nothing');
      expect(ui.prompted, ['Password: '], reason: 'a second password prompt wants something else');
      expect(server.events, ['keyboard-interactive', 'answer:right', 'answer:7']);
    });

    test('accepted, and then not sent as the second step', () async {
      server
        ..steps = [
          {'password'},
          {'keyboard-interactive'},
        ]
        ..questions = [(prompt: 'Password: ', answer: '7', echo: false)];
      final ui = _Answers(prompts: ['6', '7']);
      await signIn(target(credentialId: saved), ui);
      expect(ui.passwordRequests, 0, reason: 'only the second step failed');
      expect(server.events, [
        ...['password:right', 'keyboard-interactive', 'answer:6'],
        ...['password:right', 'keyboard-interactive', 'answer:7'],
      ]);
    });

    test('refused, it is not sent a second time in another way', () async {
      server
        ..password = 'changed'
        ..steps = [
          {'password', 'keyboard-interactive'},
        ]
        ..questions = [(prompt: 'Password: ', answer: 'changed', echo: false)];
      final ui = _Answers(passwords: ['changed'], rememberSecrets: true);
      await signIn(target(credentialId: saved, profileId: 'p'), ui);
      expect(server.events, ['password:right', 'keyboard-interactive', 'answer:changed']);
      expect(await env.vault.readPassword(saved), 'changed');
    });

    test('that cannot be read says so, and the login goes on with a typed one', () async {
      final broken = connectorWith(_vault(env, _BrokenStore()));
      await expectLater(
        signIn(target(credentialId: saved), _Answers(), using: broken),
        failure(FailureKind.secureStorageUnavailable),
      );
      expect(server.events, isEmpty);

      final ui = _Answers(passwords: ['right']);
      await signIn(target(credentialId: saved), ui, using: broken);
      expect(ui.asked.single.note, contains('locked'));
    });
  });

  group('Save in the prompt', () {
    final now = DateTime(2026);
    ConnectionProfile profile({
      Set<InheritableField> inherits = const {},
      String host = '127.0.0.1',
      int? port,
      String username = 'ann',
    }) => ConnectionProfile(
      id: 'p',
      name: 'server',
      host: host,
      port: port ?? server.port,
      username: username,
      inheritedFields: inherits,
      createdAt: now,
      updatedAt: now,
    );

    test('makes a saved password for a server that had none, once it worked', () async {
      await env.connections.upsert(profile(inherits: {InheritableField.login, InheritableField.keepAlive}));
      final ui = _Answers(passwords: ['wrong', 'right'], rememberSecrets: true);
      await signIn(target(profileId: 'p'), ui);
      final credential = (await env.credentials.getAll()).single;
      final linked = (await env.connections.getById('p'))!;
      expect(linked.credentialId, credential.id);
      expect(linked.inheritedFields, {InheritableField.keepAlive});
      expect(await env.vault.readPassword(credential.id), 'right');

      final again = _Answers();
      await signIn(target(profileId: 'p', credentialId: credential.id), again);
      expect(again.passwordRequests, 0);
    });

    test('works for an SFTP server', () async {
      await env.sftpProfiles.upsert(
        SftpProfile(
          id: 's',
          name: 's',
          host: '127.0.0.1',
          port: server.port,
          username: 'ann',
          createdAt: now,
          updatedAt: now,
        ),
      );
      await signIn(target(sftpProfileId: 's'), _Answers(passwords: ['right'], rememberSecrets: true));
      expect((await env.sftpProfiles.getById('s'))!.credentialId, (await env.credentials.getAll()).single.id);
    });

    test('not ticked, saves nothing', () async {
      await env.connections.upsert(profile());
      final ui = _Answers(passwords: ['right']);
      await signIn(target(profileId: 'p'), ui);
      expect(ui.asked.single.canSave, isTrue);
      expect(await env.credentials.getAll(), isEmpty);
    });

    test('is not offered for a server that is not saved', () async {
      final ui = _Answers(passwords: ['right'], rememberSecrets: true);
      await signIn(target(), ui);
      expect(ui.asked.single.canSave, isFalse);
      expect(await env.credentials.getAll(), isEmpty);
    });

    test('leaves nothing behind when the server was edited meanwhile, and says so', () async {
      for (final edited in [profile(host: 'other.example.com'), profile(port: 1), profile(username: 'bob')]) {
        await env.connections.upsert(edited);
        final ui = _Answers(passwords: ['right'], rememberSecrets: true);
        await signIn(target(profileId: 'p'), ui);
        env.session.clear();
        expect(await env.credentials.getAll(), isEmpty);
        expect((await env.connections.getById('p'))!.credentialId, isNull);
        expect(ui.notSaved.single, contains('not saved'));
      }
    });

    test('a store that refuses it does not undo the login, and says so', () async {
      await env.connections.upsert(profile());
      final ui = _Answers(passwords: ['right'], rememberSecrets: true);
      await signIn(target(profileId: 'p'), ui, using: connectorWith(_vault(env, _BrokenStore())));
      expect(ui.notSaved.single, contains('locked'));
    });
  });

  group('cancelling', () {
    test('while the TCP connection is being made ends the attempt at once', () async {
      final opening = Completer<SSHSocket>();
      final slow = SshConnector(
        vault: env.vault,
        verifier: env.verifier,
        history: env.history,
        keys: env.keys,
        socketFactory: (_, _, _) => opening.future,
      );
      final cancellation = ConnectCancellation();
      final attempt = slow.connect(target(), _Answers(), cancellation: cancellation);
      final failed = expectLater(attempt, failure(FailureKind.cancelled));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      cancellation.cancel();
      await failed.timeout(const Duration(seconds: 1));
      // The socket that opens after all does not stay open.
      final late = _TrackedSocket(await SSHSocket.connect('127.0.0.1', server.port));
      opening.complete(late);
      await Future<void>.delayed(Duration.zero);
      expect(late.destroyed, isTrue);
    });

    test('a prompt ends the attempt without another prompt', () async {
      server
        ..steps = [
          {'password', 'keyboard-interactive'},
        ]
        ..questions = [(prompt: 'Password: ', answer: 'right', echo: false)];
      final ui = _Answers(passwords: [null, 'right']);
      await expectLater(signIn(target(), ui), failure(FailureKind.authentication));
      expect(ui.passwordRequests, 1);
      expect(ui.prompted, isEmpty);
    });
  });

  test('no socket stays open when the key cannot be used', () async {
    final noKey = SshTarget(
      label: 'server',
      host: '127.0.0.1',
      port: server.port,
      username: 'ann',
      authMethod: AuthMethod.publicKey,
      keyId: 'gone',
    );
    late _TrackedSocket socket;
    final tracked = SshConnector(
      vault: env.vault,
      verifier: env.verifier,
      history: env.history,
      keys: env.keys,
      socketFactory: (host, port, _) async => socket = _TrackedSocket(await SSHSocket.connect(host, port)),
    );
    await expectLater(tracked.connect(noKey, _Answers()), failure(FailureKind.notFound));
    expect(socket.destroyed, isTrue);
  });

  test('a TCP connection that times out is reported as a timeout', () async {
    final slow = SshConnector(
      vault: env.vault,
      verifier: env.verifier,
      history: env.history,
      keys: env.keys,
      socketFactory: (_, _, _) async => throw const SocketException('Connection timed out, host: h, port: 22'),
    );
    await expectLater(slow.connect(target(), _Answers()), failure(FailureKind.timeout));
  });
}

CredentialVault _vault(TestEnv env, MemorySecretStore secrets) =>
    CredentialVault(secrets: secrets, credentials: env.credentials, keys: env.keys, sessionStore: env.session);

class _BrokenStore extends MemorySecretStore {
  Never _fail() => throw AppException(FailureKind.secureStorageUnavailable, 'The keyring is locked.');
  @override
  Future<String?> read(String key) async => _fail();
  @override
  Future<void> write(String key, String value) async => _fail();
}

class _TrackedSocket implements SSHSocket {
  _TrackedSocket(this._inner);
  final SSHSocket _inner;
  bool destroyed = false;

  @override
  void destroy() {
    destroyed = true;
    _inner.destroy();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Answers extends ScriptedInteraction implements SaveFailureListener {
  _Answers({super.passwords, super.rememberSecrets, List<String> prompts = const []}) : _prompts = List.of(prompts);
  final List<String> _prompts;
  final asked = <PromptTarget>[];
  final prompted = <String>[];
  final notSaved = <String>[];

  @override
  Future<SecretAnswer?> requestPassword(PromptTarget target, {bool retry = false}) {
    asked.add(target);
    return super.requestPassword(target, retry: retry);
  }

  @override
  Future<List<String>?> keyboardInteractive(PromptTarget target, SSHUserInfoRequest request) async {
    prompted.add(request.prompts.single.promptText);
    return _prompts.isEmpty ? null : [_prompts.removeAt(0)];
  }

  @override
  void secretNotSaved(String message) => notSaved.add(message);
}
