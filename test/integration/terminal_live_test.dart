@Tags(['integration'])
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';
import 'package:handu_link/features/terminal/terminal_session.dart';
import 'package:xterm2/xterm.dart' show MouseMode;

import '../support/test_env.dart';
import '../support/test_sshd.dart';

/// Terminal sessions on a real shell behind a real sshd.
void main() {
  if (!TestSshd.available) {
    test('live terminal tests', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }

  late TestSshd sshd;
  late TestEnv env;
  late TerminalSession session;

  setUpAll(() async => sshd = await TestSshd.start());
  tearDownAll(() => sshd.dispose());

  String screen() => session.terminal.buffer.getText();
  Future<void> waitFor(bool Function() condition, String what, {int seconds = 30}) async {
    final deadline = DateTime.now().add(Duration(seconds: seconds));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        final text = screen();
        fail('Timed out waiting for $what. Screen:\n${text.substring(text.length > 2000 ? text.length - 2000 : 0)}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
  }

  Future<void> prompt() => waitFor(() => screen().trimRight().endsWith('ready>'), 'the prompt');

  /// A plain prompt, so what the shell of this machine prints does not matter.
  Future<void> plainShell() async {
    session.sendText('PS1="ready> "; clear\n');
    await prompt();
  }

  setUp(() async {
    env = TestEnv();
    final name = 'client_${DateTime.now().microsecondsSinceEpoch}';
    final key = await env.vault.importKey(label: 'key', privatePem: await sshd.createClientKey(name));
    session = TerminalSession(
      id: 'live',
      target: SshTarget(
        label: 'live',
        host: '127.0.0.1',
        port: sshd.port,
        username: sshd.user,
        authMethod: AuthMethod.publicKey,
        keyId: key.id,
        keepAlive: null,
      ),
      manager: env.manager,
      interaction: ScriptedInteraction(),
      scrollback: 5000,
    );
    session.terminal.resize(90, 28);
    await session.start();
    await plainShell();
  });

  tearDown(() async {
    await session.close();
    session.dispose();
    await env.dispose();
  });

  test('colours and Unicode arrive as the program sent them', () async {
    session.sendText("clear; printf '\\033[31mred\\033[0m \\033[38;5;201mpink\\033[0m \\033[1mbold\\033[0m\\n'\n");
    await waitFor(() => screen().contains('red pink bold'), 'the colours');
    final lines = session.terminal.buffer.lines;
    var y = 0;
    while (!lines[y].getText().startsWith('red pink')) {
      y++;
    }
    final colours = {
      for (final x in [0, 4, 9]) lines[y].getForeground(x),
    };
    expect(colours, hasLength(3), reason: 'red, pink and the default');

    session.sendText("clear; printf 'ünïcødé ✓ 漢字 🌍 end\\n'\n");
    await waitFor(() => screen().contains('ünïcødé ✓ 漢字 🌍 end\n'), 'the text');
  });

  test('a password typed at a prompt is not shown', () async {
    session.sendText("clear; read -rs -p 'Password: ' p; echo; echo \"\${#p} characters\"\n");
    await waitFor(() => screen().trimRight().endsWith('Password:'), 'the question');
    session.sendText('hunter2!');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(screen(), isNot(contains('hunter2')));
    session.sendText('\r');
    await waitFor(() => screen().contains('8 characters'), 'the answer');
    expect(screen(), isNot(contains('hunter2')));
  });

  test('a new window size reaches the shell and a running program', () async {
    session.sendText('while sleep 0.1; do stty size; done\n');
    await waitFor(() => screen().contains('28 90'), 'the first size');
    session.terminal.resize(132, 43);
    await waitFor(() => screen().contains('43 132'), 'the new size in the running loop');
    session.sendText('\x03');
    await prompt();
    session.sendText('clear; echo \$COLUMNS columns\n');
    await waitFor(() => screen().contains('132 columns'), 'the new size in the shell');
  });

  test('16 MB of output keep the scrollback bounded and the shell usable', () async {
    session.sendText(
      'clear; yes "0123456789012345678901234567890123456789012345678901234567890123" | head -c 16000000'
      '; echo; echo finished\$((40+2))\n',
    );
    final watch = Stopwatch()..start();
    await waitFor(() => screen().contains('finished42'), 'the end of the output', seconds: 120);
    printOnFailure('took ${watch.elapsed}');
    expect(session.terminal.buffer.lines.length, lessThanOrEqualTo(5000));
    session.sendText('clear; echo still here\n');
    await waitFor(() => screen().contains('\nstill here') || screen().startsWith('still here'), 'the shell');
    // Fewer lines at once, more only from now on.
    session.scrollback = 1000;
    expect(session.terminal.buffer.lines.length, lessThanOrEqualTo(1000));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('Ctrl+C stops a program', () async {
    session.sendText('clear; sleep 1000; echo stopped\$((1+1))\n');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    session.sendText('\x03');
    await prompt();
    expect(screen(), contains('^C'));
  });

  for (final (program, command, shown) in [
    ('vim', r'vim -u NONE -c "set mouse=a" /dev/null', '/dev/null'),
    ('tmux', 'tmux -L swlive -f /dev/null new', '[0]'),
  ]) {
    final missing = Process.runSync('sh', ['-c', 'command -v $program']).exitCode != 0;
    test('a connection lost in $program leaves a usable terminal after reconnecting', () async {
      addTearDown(() => Process.run('tmux', ['-L', 'swlive', 'kill-server']));
      session.sendText('echo \$PPID > "${sshd.dir.path}/ppid"; echo kept; $command\n');
      await waitFor(() => session.terminal.isUsingAltBuffer && screen().contains(shown), program);

      // The server's process for this connection dies, as with a lost link.
      final pid = File('${sshd.dir.path}/ppid').readAsStringSync().trim();
      Process.runSync('kill', ['-KILL', pid]);
      await waitFor(() => session.status == TerminalStatus.disconnected, 'the loss');
      expect(session.terminal.isUsingAltBuffer, isFalse);
      expect(session.terminal.mouseMode, MouseMode.none);
      expect(session.terminal.bracketedPasteMode, isFalse);
      expect(session.terminal.cursorKeysMode, isFalse);
      expect(screen(), contains('kept'), reason: 'what was there before the program stays');

      if (session.status != TerminalStatus.connected) await session.reconnect();
      await waitFor(() => session.status == TerminalStatus.connected, 'the new connection');
      await plainShell();
      session.sendText('echo back\$((1+1))\n');
      await waitFor(() => screen().contains('back2'), 'the new shell');
      expect(session.terminal.isUsingAltBuffer, isFalse);
    }, skip: missing ? '$program is not installed' : null);
  }
}
