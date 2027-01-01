import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/configuration/app_identity.dart';

/// Nobody's personal address belongs in the app, its packages or its
/// documentation: the project is reached through its GitHub repository.
void main() {
  // Hosts whose "addresses" are not people: documentation domains, the names
  // of SSH protocol extensions and automated accounts.
  const notPeople = {
    'example.com',
    'example.org',
    'example.net',
    'example.test',
    'users.noreply.github.com',
    'openssh.com',
    'libssh.org',
    'liboqs.org',
    'ssh.com',
  };
  final address = RegExp(r'[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})');

  /// Personal mail providers; an address there is always somebody's.
  final mailbox = RegExp(
    r'[A-Za-z0-9._%+-]+@(gmail|googlemail|outlook|hotmail|live|yahoo|icloud|me|proton|protonmail|gmx|foxmail)\.[a-z]{2,}',
    caseSensitive: false,
  );

  // Other people's copyright notices keep their addresses, as their licences ask.
  bool isLicenceText(String path) =>
      path == 'THIRD_PARTY_NOTICES.txt' ||
      path.startsWith('assets/licenses/') ||
      path.startsWith('assets/fonts/') ||
      path.startsWith('packaging/linux/appimage-runtime/');

  List<String> trackedFiles() {
    final r = Process.runSync('git', ['ls-files', '-z', '--cached', '--others', '--exclude-standard']);
    if (r.exitCode != 0) return const [];
    return (r.stdout as String).split('\x00').where((f) => f.isNotEmpty && File(f).existsSync()).toList();
  }

  test('no file of the project holds a personal mailbox', () {
    final files = trackedFiles();
    if (files.isEmpty) return markTestSkipped('not a git checkout');
    final found = <String>[];
    for (final f in files.where((f) => !isLicenceText(f))) {
      final text = latin1.decode(File(f).readAsBytesSync());
      // The line only: a failure must not print the address.
      for (final m in mailbox.allMatches(text)) {
        found.add('$f:${'\n'.allMatches(text.substring(0, m.start)).length + 1}');
      }
    }
    expect(found, isEmpty);
  });

  test('what users see names no contact address', () {
    final found = <String>[];
    final shown = trackedFiles().where(
      (f) =>
          !isLicenceText(f) &&
          // Compressed pixels match by chance.
          !RegExp(r'\.(png|ico|icns|jpg)$').hasMatch(f) &&
          (f.startsWith('packaging/') ||
              f.startsWith('.github/') ||
              f.startsWith('docs/') ||
              (!f.contains('/') && f.endsWith('.md')) ||
              f.startsWith('lib/app/') ||
              f.endsWith('Runner.rc') ||
              f.endsWith('.xcconfig')),
    );
    for (final f in shown) {
      for (final m in address.allMatches(latin1.decode(File(f).readAsBytesSync()))) {
        // user@host in a command or an SSH extension is not a mailbox.
        if (!notPeople.contains(m.group(1)!.toLowerCase())) found.add('$f: host ${m.group(1)}');
      }
    }
    expect(found, isEmpty);
    expect(AppIdentity.developerUrl, startsWith('https://github.com/'));
  });
}
