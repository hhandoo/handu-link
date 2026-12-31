@Tags(['integration'])
@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/domain/services/ssh_config_parser.dart';
import 'package:handu_link/features/connections/ssh_command.dart';
import 'package:handu_link/features/connections/ssh_config_exporter.dart';
import 'package:handu_link/features/connections/ssh_config_importer.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';
import 'package:path/path.dart' as p;

/// What the app writes for OpenSSH, read by the real shell and ssh.
void main() {
  final at = DateTime(2026);
  ConnectionProfile profile(String id, {String? name, String user = 'u', String proxyJump = ''}) => ConnectionProfile(
    id: id,
    name: name ?? id,
    host: '$id.example',
    username: user,
    proxyJump: proxyJump,
    createdAt: at,
    updatedAt: at,
  );

  test('a shell passes the copied command to ssh word for word', () async {
    const user = r"o'neil $(touch pwned) `id`; \x";
    const hop = SshTarget(label: 'b', host: 'b.example', port: 2222, username: 'ops');
    final command = sshCommandFor(
      const SshTarget(label: 'h', host: 'h.example', port: 2200, username: user, jumpChain: [hop]),
    );
    final r = await Process.run('sh', ['-c', "ssh() { printf '%s\\n' \"\$@\"; }; $command"]);
    expect(r.stderr, isEmpty);
    expect((r.stdout as String).trimRight().split('\n'), ['-p', '2200', '-J', 'ops@b.example:2222', '$user@h.example']);
  });

  test('a jump host user name from a crafted file is never run by ssh', () async {
    final dir = await Directory.systemTemp.createTemp('ssh-config-export-');
    addTearDown(() => dir.delete(recursive: true));
    final planted = File(p.join(dir.path, 'planted'));
    // ssh puts the user name of a jump host unquoted into a shell command.
    final user = 'x\$(touch\${IFS}${planted.path})';
    final file = File(p.join(dir.path, 'config'));
    await file.writeAsString(SshConfigExporter.export([profile('web', proxyJump: '$user@127.0.0.1:1')], const []));
    final r = await Process.run('ssh', ['-F', file.path, '-o', 'BatchMode=yes', 'web', 'true']);
    expect(r.exitCode, isNot(0));
    expect(planted.existsSync(), isFalse);
    expect(file.readAsStringSync(), contains('ProxyCommand false'));
    final hop = SshTarget(label: 'b', host: 'b.example', username: user);
    expect(
      () => sshCommandFor(SshTarget(label: 'h', host: 'h.example', username: 'u', jumpChain: [hop])),
      throwsA(isA<AppException>()),
    );
  });

  test('user names with quotes and backslashes survive the export', () async {
    final dir = await Directory.systemTemp.createTemp('ssh-config-export-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File(p.join(dir.path, 'config'));
    for (final user in [r'CORP\jo', "o'neil", r'CORP\"jo" x']) {
      final text = SshConfigExporter.export([profile('web', user: user)], const []);
      await file.writeAsString(text);
      final r = await Process.run('ssh', ['-G', '-F', file.path, 'web']);
      expect((r.stdout as String).split('\n'), contains('user $user'), reason: '${r.stderr}');
      final read = SshConfigParser(
        fs: const IoSshConfigFileSystem(),
        homeDirectory: '/nonexistent',
        localUser: 'me',
      ).parseString(text);
      expect(read.hosts.single.user, user, reason: 'imported again');
    }
  });

  test('ssh reads the exported config as the app uses it', () async {
    final dir = await Directory.systemTemp.createTemp('ssh-config-export-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File(p.join(dir.path, 'config'));
    await file.writeAsString(
      SshConfigExporter.export([
        profile('bastion', name: 'Main bastion'),
        profile('web', user: 'john doe', proxyJump: 'ops@Main bastion'),
      ], const []),
    );
    final r = await Process.run('ssh', ['-G', '-F', file.path, 'web']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final lines = (r.stdout as String).split('\n');
    expect(lines, contains('hostname web.example'));
    expect(lines, contains('user john doe'));
    expect(lines, contains('proxyjump ops@Main-bastion'));
  });
}
