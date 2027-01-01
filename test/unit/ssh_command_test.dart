import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/connections/ssh_command.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';

import '../support/test_env.dart';

/// "Copy ssh command": what a shell reads is what the app connects to.
void main() {
  SshTarget target(
    String host, {
    String user = 'me',
    int port = 22,
    List<SshTarget> jumps = const [],
    AgentForwarding forwarding = AgentForwarding.off,
  }) => SshTarget(label: host, host: host, port: port, username: user, jumpChain: jumps, agentForwarding: forwarding);

  test('port, user, jump hosts and agent forwarding', () {
    expect(sshCommandFor(target('web.example')), 'ssh me@web.example');
    expect(sshCommandFor(target('web.example', user: '')), 'ssh web.example');
    expect(
      sshCommandFor(
        target(
          '10.0.0.5',
          port: 2200,
          jumps: [
            target('b.example', port: 2222),
            target('fe80::1', user: 'root'),
          ],
          forwarding: AgentForwarding.on,
        ),
      ),
      "ssh -p 2200 -J 'me@b.example:2222,root@[fe80::1]' -A me@10.0.0.5",
    );
  });

  test('what a shell would act on is quoted', () {
    expect(sshCommandFor(target('h.example', user: r'CORP\jo $(id);x')), r"ssh 'CORP\jo $(id);x@h.example'");
    expect(sshCommandFor(target('h.example', user: "o'neil")), r"ssh 'o'\''neil@h.example'");
  });

  test('a host, user or hop that ssh would read as an option is refused', () {
    for (final bad in [
      target('-oProxyCommand=id'),
      target('h.example', user: '-oProxyCommand=id'),
      target('h.example', user: 'a\nid'),
      target('h.example;id'),
      target('h.example', jumps: [target('b.example', user: '-J x')]),
      target('h.example', jumps: [target('b.example', user: 'a,b')]),
    ]) {
      expect(() => sshCommandFor(bad), throwsA(isA<AppException>()), reason: '${bad.username}@${bad.host}');
    }
  });

  test('the command follows group settings and every saved jump host', () async {
    final env = TestEnv();
    addTearDown(env.dispose);
    final at = DateTime(2026);
    ConnectionProfile p(String id, {String? jump, String proxyJump = '', Set<InheritableField> inherits = const {}}) =>
        ConnectionProfile(
          id: id,
          name: id,
          host: '$id.example',
          username: 'own',
          groupId: 'g',
          jumpHostId: jump,
          proxyJump: proxyJump,
          inheritedFields: inherits,
          createdAt: at,
          updatedAt: at,
        );
    await env.groups.upsert(const ConnectionGroup(id: 'g', name: 'G'));
    await env.groupSettings.save(const GroupDefaults(groupId: 'g', username: 'group-user'));
    await env.connections.upsert(p('outer', inherits: {InheritableField.username}));
    await env.connections.upsert(p('inner', jump: 'outer'));
    await env.connections.upsert(p('web', proxyJump: 'inner'));
    final resolver = SshTargetResolver(
      env.connections,
      groups: env.groups,
      groupSettings: env.groupSettings,
      proxies: env.proxies,
    );
    final t = await resolver.resolve((await env.connections.getById('web'))!, const AppSettings());
    expect(sshCommandFor(t), 'ssh -J group-user@outer.example,own@inner.example own@web.example');
  });
}
