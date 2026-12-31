import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/domain/services/known_hosts.dart';
import 'package:handu_link/domain/services/ssh_key_codec.dart';
import 'package:handu_link/features/known_hosts/trusted_keys.dart';
import 'package:handu_link/features/ssh/ssh_interaction.dart';

import '../support/test_env.dart';

void main() {
  late TestEnv env;
  late TrustedKeys keys;
  setUp(() {
    env = TestEnv(policy: HostKeyPolicy.strict);
    keys = TrustedKeys(env.knownHosts, activity: env.recorder);
  });
  tearDown(() => env.dispose());

  Future<String> publicKey() async =>
      (await SshKeyCodec.generate(KeyAlgorithmChoice.ed25519, comment: 'root@host')).info.publicKey;
  Matcher refused(String why) => throwsA(isA<AppException>().having((e) => e.message, 'message', contains(why)));

  Future<bool> accepted(String host, String fingerprint, {int port = 22}) async => (await env.verifier.verify(
    host: host,
    port: port,
    algorithm: 'ssh-ed25519',
    fingerprint: fingerprint,
    interaction: ScriptedInteraction(hostKey: HostKeyDecision.reject),
  )).$1;

  test('reads a .pub line, a known_hosts line and ssh-keyscan output', () async {
    final line = await publicKey();
    final bare = PastedHostKey.parse(line);
    expect(bare.keyType, 'ssh-ed25519');
    expect(bare.isFor('anything', 22), isTrue);
    final scanned = PastedHostKey.parse('# h:2222 SSH-2.0-OpenSSH_9.6\n[h]:2222 $line\n');
    expect(scanned.fingerprint, bare.fingerprint);
    expect(scanned.isFor('h', 2222), isTrue);
    expect(scanned.isFor('h', 22), isFalse);
  });

  test('refuses what is not one whole public key', () async {
    final line = await publicKey();
    final [type, blob, ...] = line.split(' ');
    expect(() => PastedHostKey.parse(''), refused('Paste'));
    expect(() => PastedHostKey.parse('hello'), refused('not a public host key'));
    expect(() => PastedHostKey.parse('$line\n${line.replaceAll('root', 'x')}'), refused('one key'));
    expect(() => PastedHostKey.parse('-----BEGIN OPENSSH PRIVATE KEY-----'), refused('private key'));
    expect(() => PastedHostKey.parse('$type ${blob.substring(0, blob.length - 8)}'), refused('damaged'));
    expect(() => PastedHostKey.parse('$type AAAA@@@'), refused('damaged'));
    expect(() => PastedHostKey.parse('ssh-rsa $blob'), refused('damaged'), reason: 'another type inside');
    expect(() => PastedHostKey.parse('ssh-dss $blob'), refused('supported'));
    expect(() => PastedHostKey.parse('@cert-authority * $line'), refused('@cert-authority'));
  });

  test('a key added by hand lets the strict policy connect, to that host only', () async {
    final key = PastedHostKey.parse(await publicKey());
    expect(await accepted('web', key.fingerprint, port: 2222), isFalse);
    expect((await keys.check('web', 2222, key)).status, HostKeyStatus.unknown);
    await keys.trust('web', 2222, key, replacing: const []);
    expect(await accepted('web', key.fingerprint, port: 2222), isTrue);
    expect(await accepted('web', key.fingerprint), isFalse);
    await expectLater(keys.check('web', 2222, key), refused('already trusted'));
  });

  test('replacing takes the old key away, for this host only', () async {
    final old = PastedHostKey.parse(await publicKey());
    final fresh = PastedHostKey.parse(await publicKey());
    await env.knownHosts.add(
      KnownHost(
        id: 'shared',
        hostPattern: 'web,db',
        keyType: old.keyType,
        fingerprint: old.fingerprint,
        createdAt: DateTime(2026),
      ),
    );
    final check = await keys.check('web', 22, fresh);
    expect(check.status, HostKeyStatus.changed);
    await expectLater(keys.trust('web', 22, fresh, replacing: const []), refused('changed meanwhile'));
    await keys.trust('web', 22, fresh, replacing: check.conflicting);
    expect(await accepted('web', fresh.fingerprint), isTrue);
    expect(await accepted('web', old.fingerprint), isFalse);
    expect(await accepted('db', old.fingerprint), isTrue);
  });

  test('a revoked key is refused everywhere and cannot be added', () async {
    final key = PastedHostKey.parse(await publicKey());
    await keys.trust('web', 22, key, replacing: const []);
    await keys.revoke((await env.knownHosts.getAll()).single);
    env.policy = HostKeyPolicy.ask;
    final ui = ScriptedInteraction();
    final (ok, why) = await env.verifier.verify(
      host: 'other',
      port: 22,
      algorithm: 'ssh-ed25519',
      fingerprint: key.fingerprint,
      interaction: ui,
    );
    expect(ok, isFalse);
    expect(why!.message, contains('revoked'));
    expect(ui.hostKeyRequests, isEmpty);
    await expectLater(keys.check('other', 22, key), refused('revoked'));
  });

  test('host patterns are not hosts', () async {
    final key = PastedHostKey.parse(await publicKey());
    for (final host in ['*', 'a,b', 'a b', '']) {
      await expectLater(keys.check(host, 22, key), refused('one host name'));
    }
  });

  test('the host of an entry, when it stands for one', () {
    ({String host, int port})? of(String pattern) => singleHostOf(
      KnownHost(id: 'x', hostPattern: pattern, keyType: 't', fingerprint: 'f', createdAt: DateTime(2026)),
    );
    expect(of('web'), (host: 'web', port: 22));
    expect(of('[2001:db8::1]:2222'), (host: '2001:db8::1', port: 2222));
    expect(of('a,b'), isNull);
    expect(of('*.example.com'), isNull);
    expect(of('|1|aa|bb'), isNull);
  });
}
