import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/domain/services/ssh_config_parser.dart';
import 'package:handu_link/domain/services/ssh_key_codec.dart';
import 'package:handu_link/features/connections/ssh_config_importer.dart';
import 'package:handu_link/features/credentials/credential_vault.dart';
import 'package:path/path.dart' as p;

import '../support/lock_fakes.dart';
import '../support/test_env.dart';

void main() {
  late TestEnv env;
  late SshConfigImporter importer;
  setUp(() {
    env = TestEnv();
    importer = SshConfigImporter(
      connections: env.connections,
      forwards: env.forwards,
      vault: env.vault,
      keys: env.keys,
    );
  });
  tearDown(() => env.dispose());

  SshConfigParseResult parse(String config) => SshConfigParser(
    fs: const IoSshConfigFileSystem(),
    homeDirectory: '/nonexistent',
    localUser: 'me',
  ).parseString(config);

  test('an identity file on a network share is never opened', () async {
    final host = SshConfigHost('a')
      ..hostName = 'a.example'
      ..user = 'me';
    host.identityFiles.addAll([r'\\attacker\share\key', '//attacker/share/key']);
    final result = await importer.import([ImportCandidate(host, selected: true)], settings: const AppSettings());
    expect(result.created, 1);
    expect(result.keysImported, 0);
    expect(result.warnings.where((w) => w.contains('network share')), hasLength(2));
  });

  test('variables are kept, secret-looking ones in the credential store only', () async {
    final parsed = parse('Host a\n User me\n SetEnv LANG=C.UTF-8 API_TOKEN=hunter2 1BAD=x\n');
    final result = await importer.import(await importer.candidates(parsed), settings: const AppSettings());
    final c = (await env.connections.getAll()).single;
    expect(c.envVars.map((v) => (v.name, v.value, v.secret)), [('LANG', 'C.UTF-8', false), ('API_TOKEN', '', true)]);
    expect(await env.vault.envValues(SecretScope.connection(c.id), c.envVars), {
      'LANG': 'C.UTF-8',
      'API_TOKEN': 'hunter2',
    });
    expect(result.warnings.single, contains('1BAD'));
    expect(result.warnings.single, isNot(contains('=x')));
  });

  test('without a credential store the hosts are imported all the same', () async {
    final store = FlakySecretStore()..failing = true;
    final flaky = SshConfigImporter(
      connections: env.connections,
      forwards: env.forwards,
      vault: CredentialVault(secrets: store, credentials: env.credentials, keys: env.keys, sessionStore: env.session),
      keys: env.keys,
    );
    final parsed = parse('Host a\n User me\n SetEnv LANG=C API_TOKEN=hunter2\nHost b\n User me\n');
    final result = await flaky.import(await flaky.candidates(parsed), settings: const AppSettings());
    final all = {for (final c in await env.connections.getAll()) c.name: c};
    expect(all.keys, unorderedEquals(['a', 'b']));
    expect(all['a']!.envVars.map((v) => (v.name, v.value)), [('LANG', 'C')]);
    expect(result.warnings.single, allOf(contains('secret names'), isNot(contains('hunter2'))));
  });

  test('times the app cannot use take a value it can', () async {
    final parsed = parse(
      'Host none\n User me\n ConnectTimeout 0\nHost long\n User me\n ConnectTimeout 1h\n ServerAliveInterval 2h\n',
    );
    await importer.import(await importer.candidates(parsed), settings: const AppSettings(connectTimeoutSeconds: 20));
    final all = {for (final c in await env.connections.getAll()) c.name: c};
    expect(all['none']!.connectTimeoutSeconds, 20);
    expect((all['long']!.connectTimeoutSeconds, all['long']!.keepAliveSeconds), (300, 3600));
  });

  test('a forward on all interfaces is imported with a warning', () async {
    final parsed = parse('Host a\n HostName a.example\n User me\n DynamicForward *:1080\n LocalForward 8080 db:5432\n');
    final result = await importer.import(await importer.candidates(parsed), settings: const AppSettings());
    expect(result.forwardsCreated, 2);
    expect(result.warnings.single, allOf(contains('a:'), contains('1080'), contains('all interfaces')));
    final rules = await env.forwards.getAll();
    expect(rules.firstWhere((r) => r.type == ForwardType.dynamic).bindHost, '0.0.0.0');
  });

  test('an identity file that is already saved links that key, even when another has the same name', () async {
    final dir = await Directory.systemTemp.createTemp('ssh-config-');
    addTearDown(() => dir.delete(recursive: true));
    final laptop = await SshKeyCodec.generate(KeyAlgorithmChoice.ed25519, comment: 'laptop');
    final work = await SshKeyCodec.generate(KeyAlgorithmChoice.ed25519, comment: 'work');
    // Labels are not unique: both were imported from a file named id_ed25519.
    await env.vault.importKey(label: 'id_ed25519', privatePem: laptop.privatePem);
    final saved = await env.vault.importKey(label: 'id_ed25519', privatePem: work.privatePem);
    final file = File(p.join(dir.path, 'id_ed25519'))..writeAsStringSync(work.privatePem);

    final host = SshConfigHost('work')
      ..hostName = 'work.example'
      ..user = 'me';
    host.identityFiles.add(file.path);
    final result = await importer.import([ImportCandidate(host, selected: true)], settings: const AppSettings());
    expect(result.keysImported, 0);
    expect(result.warnings, isEmpty);
    final profile = (await env.connections.getAll()).single;
    expect(profile.keyId, saved.id);
    expect(profile.authMethod, AuthMethod.publicKey);
    expect(await env.keys.getAll(), hasLength(2), reason: 'nothing imported twice');
  }, skip: Platform.isWindows ? 'POSIX paths' : null);

  test('reading a config file stops at the size limit', () async {
    final dir = await Directory.systemTemp.createTemp('ssh-config-');
    addTearDown(() => dir.delete(recursive: true));
    final small = File(p.join(dir.path, 'small'))..writeAsStringSync('Host a\n');
    final big = File(p.join(dir.path, 'big'))..writeAsBytesSync(List.filled(SshConfigParser.maxFileBytes + 1, 0x23));
    final exact = File(p.join(dir.path, 'exact'))..writeAsBytesSync(List.filled(SshConfigParser.maxFileBytes, 0x23));
    const fs = IoSshConfigFileSystem();
    expect(fs.read(small.path), 'Host a\n');
    expect(fs.read(exact.path), hasLength(SshConfigParser.maxFileBytes));
    expect(() => fs.read(big.path), throwsA(isA<SshConfigFileTooLarge>()));
    expect(fs.read(p.join(dir.path, 'missing')), isNull);

    final parsed = SshConfigParser(fs: fs, homeDirectory: dir.path, localUser: 'me').parseFile(big.path);
    expect(parsed.hosts, isEmpty);
    expect(parsed.warnings.single, contains('larger than 1 MiB'));
  }, skip: Platform.isWindows ? 'POSIX paths' : null);
}
