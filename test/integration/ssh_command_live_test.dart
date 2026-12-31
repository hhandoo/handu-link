@Tags(['integration'])
@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/connections/ssh_command.dart';
import 'package:handu_link/features/connections/ssh_config_exporter.dart';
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
    const hop = SshTarget(label: 'b', host: 'b.example', port: 2222, username: 'a b');
    final command = sshCommandFor(
      const SshTarget(label: 'h', host: 'h.example', port: 2200, username: user, jumpChain: [hop]),
    );
    final r = await Process.run('sh', ['-c', "ssh() { printf '%s\\n' \"\$@\"; }; $command"]);
    expect(r.stderr, isEmpty);
    expect((r.stdout as String).trimRight().split('\n'), ['-p', '2200', '-J', 'a b@b.example:2222', '$user@h.example']);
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
