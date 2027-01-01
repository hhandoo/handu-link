@Tags(['integration'])
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:handu_link/app/app.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/core/platform/app_window.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/ssh/ssh_connection.dart';
import 'package:handu_link/features/ssh/ssh_interaction.dart';
import 'package:handu_link/features/ssh/ui/dialog_ssh_interaction.dart';
import 'package:handu_link/features/terminal/terminal_session.dart';
import 'package:handu_link/features/terminal/workspace_controller.dart';
import 'package:handu_link/features/terminal/workspace_model.dart';
import 'package:handu_link/features/updates/update_providers.dart';
import 'package:xterm2/xterm.dart' show TerminalView;

import '../support/cuttable_relay.dart';
import '../support/fake_releases.dart';
import '../support/fonts.dart';
import '../support/test_env.dart';
import '../support/test_sshd.dart';

/// Takes the screenshots in docs/screenshots: tool/screenshots.sh runs it.
///
/// The app runs against a real sshd on this machine, so the terminal, the
/// file browser and the Server Monitor show real output and real figures.
/// The other servers in the list are examples: nothing connects to them.
void main() {
  final shotsDir = Platform.environment['SHOTS_DIR'];
  if (shotsDir == null || !TestSshd.available) {
    test('screenshots', () {}, skip: 'Run tool/screenshots.sh (needs SHOTS_DIR and an OpenSSH server)');
    return;
  }
  LiveTestWidgetsFlutterBinding();

  testWidgets(
    'screenshots',
    (tester) async {
      await loadAppFonts();
      final mono = File('/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf');
      if (mono.existsSync()) {
        for (final family in ['monospace', 'DejaVu Sans Mono']) {
          final loader = FontLoader(family)..addFont(Future.value(ByteData.sublistView(mono.readAsBytesSync())));
          await loader.load();
        }
      }
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final sshd = await TestSshd.start();
      addTearDown(sshd.dispose);
      final env = TestEnv();
      final files = await _demoFiles();
      addTearDown(() => files.delete(recursive: true));
      final key = await env.vault.importKey(
        label: 'Home lab (ed25519)',
        privatePem: await sshd.createClientKey('demo'),
      );
      await _seed(env, port: sshd.port, user: sshd.user, keyId: key.id);

      final boundary = GlobalKey();
      Future<void> shot(String name) async {
        await tester.pump(const Duration(milliseconds: 400));
        // Say which step went wrong, rather than only at the end.
        final error = tester.takeException();
        if (error != null) fail('Before the "$name" screenshot: $error');
        final render = boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await render.toImage(pixelRatio: 2);
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        File(p.join(shotsDir, '$name.png')).writeAsBytesSync(png!.buffer.asUint8List());
      }

      Future<void> until(bool Function() condition, String what, {int seconds = 20}) async {
        final deadline = DateTime.now().add(Duration(seconds: seconds));
        while (!condition()) {
          if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for $what');
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.pump(const Duration(milliseconds: 100));
      }

      Future<void> wait(Duration time) async {
        final end = DateTime.now().add(time);
        while (DateTime.now().isBefore(end)) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      void go(String location) => rootNavigatorKey.currentContext!.go(location);

      // As on a desktop: the app's own title bar and window buttons.
      AppWindow.customFrame.value = true;
      addTearDown(() => AppWindow.customFrame.value = false);
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(env.db),
              secretStoreProvider.overrideWithValue(env.secrets),
              sshInteractionProvider.overrideWithValue(DialogSshInteraction(rootNavigatorKey)),
              releaseSourceProvider.overrideWithValue(const NoReleases()),
              initialSettingsProvider.overrideWithValue(
                const AppSettings(monitoredServers: ['live'], monitorIntervalSeconds: 2),
              ),
            ],
            child: const HanduLinkApp(initialLocation: '/connections'),
          ),
        ),
      );
      final container = ProviderScope.containerOf(tester.element(find.byType(HanduLinkApp)));
      final workspace = container.read(workspaceProvider.notifier);
      await until(() => find.text('build-server').evaluate().isNotEmpty, 'the connection list');
      await shot('connections');

      // Connecting for the first time asks about the host key.
      await tester.tap(find.text('build-server').first);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(find.text('build-server').first);
      await until(() => find.text('Trust & connect').evaluate().isNotEmpty, 'the host key dialog');
      await shot('host-key');
      await tester.tap(find.text('Trust & connect'));
      await until(() => workspace.focusedSession?.status == TerminalStatus.connected, 'the session');
      final session = workspace.focusedSession!;
      String screen(TerminalSession s) => s.terminal.buffer.getText();
      await until(() => screen(session).contains(r'$') || screen(session).contains('#'), 'a prompt');
      await until(() => session.terminal.viewWidth > 100, 'terminal resize');
      await tester.tap(find.byType(TerminalView).first);

      // Real work for the terminal and the monitor to show: one to three
      // compression jobs at a time, for about 14 minutes. setsid gives the
      // loop its own process group, which it stops as a whole.
      final load = await Process.start('setsid', [
        'sh',
        '-c',
        r'trap "kill 0" TERM; for n in 2 3 1 2 0 3 1 2 3 0 1 2 1 3; do '
            r'for j in $(seq $n); do timeout 55 sh -c "gzip -9 < /dev/urandom > /dev/null" & done; sleep 60; done',
      ]);
      addTearDown(load.kill);

      session.sendText(
        "PS1='\\[\\e[1;32m\\]\\u@\\h\\[\\e[0m\\]:\\[\\e[1;34m\\]\\W\\[\\e[0m\\]\\\$ '; "
        'cd ${files.path}/server/www; clear\n',
      );
      await wait(const Duration(milliseconds: 500));
      session.sendText('uname -srm; uptime\nls -l --color=always\ndf -h / | cat\n');
      await until(() => screen(session).contains('Filesystem'), 'command output');

      // A second pane on the same connection, running htop.
      workspace.splitFocused(SplitAxis.horizontal);
      await until(
        () => workspace.focusedSession != session && workspace.focusedSession?.status == TerminalStatus.connected,
        'the split session',
      );
      final second = workspace.focusedSession!;
      await until(() => screen(second).contains(r'$') || screen(second).contains('#'), 'a prompt in the split');
      second.sendText('htop --sort-key=PERCENT_CPU --filter=gzip\n');
      await wait(const Duration(seconds: 3));
      workspace.focus(session.id);
      await shot('terminal');

      // Command palette.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await wait(const Duration(milliseconds: 500));
      await tester.enterText(find.byType(TextField).last, 'web');
      await shot('command-palette');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await wait(const Duration(milliseconds: 300));

      // The monitor's live view covers 15 minutes, and it only reads while
      // it is open: let it fill most of that. SHOTS_QUICK=1 waits 20 s
      // instead, for checking a design change (the chart is then short).
      go('/monitor?server=live');
      final quick = Platform.environment['SHOTS_QUICK'] == '1';
      await wait(quick ? const Duration(seconds: 20) : const Duration(minutes: 12, seconds: 30));
      await shot('server-monitor');

      // Files: local on the left, the server on the right.
      go('/sftp?profile=live');
      await wait(const Duration(seconds: 2));
      final edit = find.byIcon(LucideIcons.pencilLine);
      await until(() => edit.evaluate().length >= 2, 'both panes');
      for (final (i, dir) in [(0, '${files.path}/local/website'), (1, '${files.path}/server/www')]) {
        await tester.tap(edit.at(i));
        await tester.pump();
        await tester.enterText(find.byType(TextField), dir);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await wait(const Duration(seconds: 1));
      }
      await shot('sftp');

      go('/sftp/servers');
      await wait(const Duration(seconds: 1));
      await shot('sftp-connections');

      go('/dashboard');
      await wait(const Duration(seconds: 1));
      await shot('overview');

      go('/snippets');
      await wait(const Duration(seconds: 1));
      await shot('snippets');

      go('/forwarding');
      await wait(const Duration(seconds: 1));
      await shot('port-forwarding');

      await container.read(settingsProvider.notifier).update((s) => s.copyWith(themePreference: ThemePreference.light));
      go('/connections');
      await wait(const Duration(seconds: 1));
      await shot('connections-light');
      await container.read(settingsProvider.notifier).update((s) => s.copyWith(themePreference: ThemePreference.dark));

      // Real transfers in every state: with this server, and with a second
      // one whose line is cut.
      final relay = await CuttableRelay.start(sshd.port);
      addTearDown(relay.close);
      final build = (await env.connections.getById('live'))!;
      await env.connections.upsert(build.copyWith(id: 'archive', name: 'archive-01', port: relay.port));
      Future<SshConnection> connect(String id, SshInteraction interaction) async {
        final target = await container
            .read(targetResolverProvider)
            .resolve((await env.connections.getById(id))!, container.read(settingsProvider));
        return container.read(connectionManagerProvider).connect(target.withoutSessionOptions(), interaction);
      }

      final server = await connect('live', DialogSshInteraction(rootNavigatorKey));
      final archive = await connect('archive', ScriptedInteraction());
      await container.read(settingsProvider.notifier).update((s) => s.copyWith(transferConcurrency: 4));
      final queue = container.read(transferQueueProvider);
      Directory(p.join(files.path, 'local/downloads')).createSync();
      TransferTask transfer(String name, SshConnection on, {String? as, bool upload = false, bool dir = false}) =>
          queue.enqueue(
            direction: upload ? TransferDirection.upload : TransferDirection.download,
            localPath: p.join(files.path, upload ? 'local/website' : 'local/downloads', as ?? name),
            remotePath: p.join(files.path, upload ? 'server/incoming' : 'server/releases', name),
            isDirectory: dir,
            connection: on,
          );

      transfer('missing-notes.pdf', server);
      for (final name in ['checksums.txt', 'handbook.pdf']) {
        transfer(name, server);
      }
      Directory(p.join(files.path, 'server/incoming')).createSync();
      transfer('site', server, as: 'assets', upload: true, dir: true);
      await until(() => queue.activeCount == 0, 'the small transfers');
      final paused = transfer('dataset-2026.tar', server);
      await until(() => paused.progress > 0.12, 'some of the paused transfer', seconds: 60);
      await queue.pause(paused);
      final interrupted = transfer('photos-2026.tar', archive);
      await until(() => interrupted.progress > 0.55, 'most of the interrupted transfer', seconds: 120);
      relay
        ..refuse = true
        ..cut();
      transfer('disk-image.iso', server);
      final active = transfer('database-dump.sql.gz', server);
      go('/transfers');
      await until(() => active.progress > 0.3, 'running transfers', seconds: 120);
      // The notice about the cut is told on other pages.
      await wait(const Duration(seconds: 9));
      expect(
        queue.tasks.map((t) => t.status).toSet(),
        containsAll(<TransferStatus>[
          TransferStatus.running,
          TransferStatus.paused,
          TransferStatus.interrupted,
          TransferStatus.failed,
          TransferStatus.completed,
        ]),
      );
      await shot('transfers');
      for (final t in queue.tasks.where((t) => !t.isFinished).toList()) {
        await queue.cancel(t);
      }
      await env.connections.delete('archive');
      // Until their notices are gone.
      await wait(const Duration(seconds: 12));

      // The phone layout: one pane, and the extra row of keys.
      // A phone has no window buttons.
      AppWindow.customFrame.value = false;
      second.sendText('q');
      workspace.closeSession(second.id);
      tester.view
        ..physicalSize = const Size(412, 892)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.binding.setSurfaceSize(const Size(412, 892));
      go('/connections');
      await wait(const Duration(seconds: 1));
      await shot('phone-connections');
      go('/terminal');
      await wait(const Duration(seconds: 1));
      // Printed at the phone's width, so nothing wraps.
      session.sendText('clear; ls --color=always; df -h / | cat\n');
      await wait(const Duration(seconds: 1));
      await shot('phone-terminal');

      workspace.closeAll();
      await wait(const Duration(milliseconds: 500));
      await tester.pumpWidget(const SizedBox.shrink());
      await wait(const Duration(milliseconds: 500));
      await env.dispose();
    },
    timeout: const Timeout(Duration(minutes: 25)),
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );
}

/// Example folders for the file browser: a website on "this computer", and
/// the copy on the server.
Future<Directory> _demoFiles() async {
  final root = Directory(p.join(Directory.systemTemp.path, 'demo'));
  if (root.existsSync()) root.deleteSync(recursive: true);
  void file(String path, int size) {
    final f = File(p.join(root.path, path))..createSync(recursive: true);
    f.writeAsBytesSync(List.filled(size, 0x20));
  }

  for (final base in ['local/website', 'server/www']) {
    file('$base/index.html', 18432);
    file('$base/about.html', 9216);
    file('$base/assets/css/site.css', 24576);
    file('$base/assets/js/app.js', 88064);
    file('$base/assets/img/hero.webp', 412000);
    file('$base/robots.txt', 64);
    file('$base/sitemap.xml', 3100);
  }
  file('local/website/blog/2026-12-launch.md', 5120);
  file('local/website/package.json', 870);
  file('server/www/logs/access.log', 2400000);
  file('server/www/logs/error.log', 18000);
  file('server/www/backups/site-2026-12-01.tar.gz', 15800000);
  file('server/www/backups/site-2026-12-08.tar.gz', 16100000);
  file('server/releases/checksums.txt', 900);
  file('server/releases/handbook.pdf', 2700000);
  // Empty, so they take no room; as much crosses as if they were not.
  for (final (name, megabytes) in [
    ('dataset-2026.tar', 90),
    ('photos-2026.tar', 60),
    ('disk-image.iso', 3400),
    ('database-dump.sql.gz', 260),
  ]) {
    File(p.join(root.path, 'server/releases', name)).openSync(mode: FileMode.write)
      ..truncateSync(megabytes << 20)
      ..closeSync();
  }
  return root;
}

/// A believable set of servers. Only `build-server` (this machine's test
/// sshd) is real; the rest use example addresses.
Future<void> _seed(TestEnv env, {required int port, required String user, required String keyId}) async {
  final now = DateTime.now();
  const groups = [
    ConnectionGroup(id: 'prod', name: 'Production', sortOrder: 0),
    ConnectionGroup(id: 'staging', name: 'Staging', sortOrder: 1),
    ConnectionGroup(id: 'lab', name: 'Home lab', sortOrder: 2),
  ];
  for (final g in groups) {
    await env.groups.upsert(g);
  }
  final deploy = await env.vault.savePassword(label: 'Deploy account', username: 'deploy', password: 'not-a-real-1');
  final servers = [
    ('web-01', 'web-01.example.com', 'deploy', 'prod', ['web', 'nginx'], EnvironmentTag.production, true),
    ('web-02', 'web-02.example.com', 'deploy', 'prod', ['web', 'nginx'], EnvironmentTag.production, false),
    ('db-primary', 'db-1.example.com', 'deploy', 'prod', ['postgres'], EnvironmentTag.production, true),
    ('cache-01', '10.0.4.12', 'deploy', 'prod', ['redis'], EnvironmentTag.production, false),
    ('api-staging', 'api.staging.example.com', 'deploy', 'staging', ['api', 'docker'], EnvironmentTag.staging, false),
    ('staging-db', '10.20.0.5', 'deploy', 'staging', ['postgres'], EnvironmentTag.staging, false),
    ('nas', '192.168.1.20', 'admin', 'lab', ['storage'], EnvironmentTag.none, false),
    ('pi-hole', '192.168.1.2', 'pi', 'lab', ['dns', 'raspberry-pi'], EnvironmentTag.none, false),
  ];
  var i = 0;
  for (final (name, host, username, group, tags, environment, favorite) in servers) {
    i++;
    await env.connections.upsert(
      ConnectionProfile(
        id: name,
        name: name,
        host: host,
        username: username,
        groupId: group,
        tags: tags,
        environment: environment,
        favorite: favorite,
        credentialId: deploy.id,
        description: '',
        createdAt: now,
        updatedAt: now,
        lastConnectedAt: now.subtract(Duration(hours: i * 7)),
        connectCount: 20 - i,
      ),
    );
  }
  await env.connections.upsert(
    ConnectionProfile(
      id: 'live',
      name: 'build-server',
      host: '127.0.0.1',
      port: port,
      username: user,
      authMethod: AuthMethod.publicKey,
      keyId: keyId,
      groupId: 'lab',
      tags: const ['ci', 'docker'],
      environment: EnvironmentTag.development,
      favorite: true,
      createdAt: now,
      updatedAt: now,
    ),
  );

  final snippets = [
    ('Disk usage', 'df -h {{path:/}}', 'Ops', 'Free space on a filesystem'),
    ('Follow a service log', 'journalctl -u {{service:nginx}} -f', 'Ops', 'Live log of a systemd unit'),
    ('Restart a service', 'sudo systemctl restart {{service}}', 'Ops', 'Asks before it runs'),
    ('Largest folders', 'du -xh {{path:.}} --max-depth=1 | sort -h | tail -n 15', 'Ops', ''),
    ('Running containers', 'docker ps --format "table {{.Names}}\\t{{.Status}}\\t{{.Ports}}"', 'Docker', ''),
    ('Container logs', 'docker logs --tail 200 -f {{container}}', 'Docker', ''),
    ('Database size', r"psql -c '\l+'", 'Postgres', 'Every database with its size'),
  ];
  for (final (name, command, folder, description) in snippets) {
    await env.snippets.upsert(
      CommandSnippet(
        id: name,
        name: name,
        command: command,
        folder: folder,
        description: description,
        alwaysConfirm: name.startsWith('Restart'),
        createdAt: now,
        updatedAt: now,
      ),
    );
  }

  final forwards = [
    ('Postgres', 'db-primary', ForwardType.local, 5433, 'localhost', 5432),
    ('Grafana', 'web-01', ForwardType.local, 3000, '10.0.4.30', 3000),
    ('Browse via the lab', 'nas', ForwardType.dynamic, 1080, '', 0),
    ('Share a dev server', 'api-staging', ForwardType.remote, 8080, 'localhost', 5173),
  ];
  for (final (name, connection, type, port, host, target) in forwards) {
    await env.forwards.upsert(
      PortForwardRule(
        id: name,
        name: name,
        connectionId: connection,
        type: type,
        bindPort: port,
        targetHost: host,
        targetPort: target,
        createdAt: now,
      ),
    );
  }
  // File servers, saved apart from the SSH connections.
  final sftp = [
    ('Media library', 'nas.home.arpa', 'media', 'lab', '/volume1/media', true, 2),
    ('Website uploads', 'files.example.com', 'deploy', 'prod', '/srv/www', true, 26),
    ('Backups', 'backup.example.com', 'backup', 'prod', '/backups', false, 300),
    ('Staging assets', 'assets.staging.example.com', 'deploy', 'staging', '', false, null),
  ];
  for (final (i, (name, host, user, group, path, fav, minutesAgo)) in sftp.indexed) {
    await env.sftpProfiles.upsert(
      SftpProfile(
        id: 'sftp-$i',
        name: name,
        host: host,
        username: user,
        groupId: group,
        authMethod: AuthMethod.publicKey,
        keyId: keyId,
        remotePath: path,
        favorite: fav,
        createdAt: now,
        updatedAt: now,
        lastConnectedAt: minutesAgo == null ? null : now.subtract(Duration(minutes: minutesAgo)),
        connectCount: minutesAgo == null ? 0 : 3,
      ),
    );
  }
}
