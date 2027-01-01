@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/app.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/file_source.dart';
import 'package:handu_link/features/sftp/sftp_session.dart';
import 'package:handu_link/features/sftp/ui/text_editor_dialog.dart';
import 'package:handu_link/features/sftp/ui/text_editor_field.dart';
import 'package:handu_link/features/ssh/ui/dialog_ssh_interaction.dart';
import 'package:handu_link/features/terminal/workspace_controller.dart';
import 'package:handu_link/shared/widgets/common.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../support/cuttable_relay.dart';
import '../support/fonts.dart';
import '../support/test_env.dart';
import '../support/test_sshd.dart';

/// The whole app over a real server whose connection drops while a file is
/// being edited. Set SHOTS_DIR to save screenshots.
void main() {
  if (!TestSshd.available) {
    test('live editor test', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }
  LiveTestWidgetsFlutterBinding();

  testWidgets('the text outlives the connection and is saved over the next one', (tester) async {
    await loadAppFonts();
    final records = <LogRecord>[];
    final logs = Logger.root.onRecord.listen(records.add);
    addTearDown(logs.cancel);
    await tester.binding.setSurfaceSize(const Size(1360, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final sshd = await TestSshd.start();
    final relay = await CuttableRelay.start(sshd.port);
    final dir = Directory(Directory.systemTemp.createTempSync('editor-live-').resolveSymbolicLinksSync());
    final file = File(p.join(dir.path, 'app.conf'))..writeAsStringSync('port = 80\n');
    final env = TestEnv(policy: HostKeyPolicy.ask);
    final key = await env.vault.importKey(label: 'live', privatePem: await sshd.createClientKey('live'));
    await env.sftpProfiles.upsert(
      SftpProfile(
        id: 's',
        name: 'Web server',
        host: '127.0.0.1',
        port: relay.port,
        username: sshd.user,
        authMethod: AuthMethod.publicKey,
        keyId: key.id,
        remotePath: dir.path,
        keepAliveSeconds: 0,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ),
    );
    final boundary = GlobalKey();
    Future<void> shot(String name) async {
      final shots = Platform.environment['SHOTS_DIR'];
      if (shots == null) return;
      final image = await (boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage();
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      File(p.join(shots, '$name.png')).writeAsBytesSync(png!.buffer.asUint8List());
    }

    Future<void> until(bool Function() done, String what) async {
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (!done()) {
        if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for $what');
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 300));
    }

    bool shown(String text) => find.textContaining(text).evaluate().isNotEmpty;

    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(env.db),
            secretStoreProvider.overrideWithValue(env.secrets),
            sshInteractionProvider.overrideWithValue(DialogSshInteraction(rootNavigatorKey)),
          ],
          child: const HanduLinkApp(initialLocation: '/sftp?server=s'),
        ),
      ),
    );
    final container = ProviderScope.containerOf(tester.element(find.byType(HanduLinkApp)));
    await until(() => shown('Trust & connect'), 'the host key question');
    await tester.tap(find.text('Trust & connect'));
    await until(() => shown('app.conf'), 'the listing');

    await tester.tap(find.text('app.conf'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.sendKeyEvent(LogicalKeyboardKey.f4);
    final editor = find.byType(TextEditorField);
    await until(() => editor.evaluate().isNotEmpty, 'the editor');
    final body = find.descendant(of: editor, matching: find.byType(TextField));
    await tester.enterText(body, 'port = 443\ncolour = purple-rhinoceros\n');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    await shot('editor');

    Future<void> save() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    }

    relay
      ..refuse = true
      ..cut();
    await until(() => shown('Not connected. Your text is kept here.'), 'word of the lost connection');
    await save();
    await until(() => shown('Not saved: Not connected to the server.'), 'the reason');
    await shot('disconnected');
    expect(file.readAsStringSync(), 'port = 80\n');
    expect(tester.widget<TextEditorField>(editor).controller.text, contains('purple-rhinoceros'));

    relay.refuse = false;
    await tester.tap(find.descendant(of: find.byType(NoticePanel), matching: find.text('Reconnect')));
    await until(() => container.read(sftpSessionProvider).isConnected, 'the new connection');
    expect(find.textContaining('Your text is kept here'), findsNothing);
    await save();
    await until(() => find.widgetWithText(Pill, 'Modified').evaluate().isEmpty, 'the save');
    await shot('saved');
    expect(file.readAsStringSync(), 'port = 443\ncolour = purple-rhinoceros\n');
    expect(dir.listSync(), hasLength(1));

    // The path and the result are recorded, never the text.
    await tester.pump(const Duration(milliseconds: 500));
    final events = [
      for (final e in await env.activity.query(const ActivityFilter()))
        if (e.action == 'edit') e,
    ];
    expect([for (final e in events) e.outcome], unorderedEquals([ActivityOutcome.failure, ActivityOutcome.success]));
    expect({for (final e in events) e.target}, {file.path});
    expect(events.map((e) => e.summary), contains('Edited app.conf on Web server'));
    for (final e in events) {
      expect('${e.summary} ${e.details}', isNot(contains('rhinoceros')));
    }
    expect(records, isNotEmpty);
    expect(records.map((r) => '${r.message} ${r.error}'), everyElement(isNot(contains('rhinoceros'))));

    // The saved connection leads somewhere else by the time it is back.
    final saved = (await env.sftpProfiles.getById('s'))!;
    await env.sftpProfiles.upsert(saved.copyWith(host: 'localhost'));
    relay.cut();
    await until(() => shown('Not connected. Your text is kept here.'), 'word of the second loss');
    await tester.enterText(body, 'port = 8443\n');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.descendant(of: find.byType(NoticePanel), matching: find.text('Reconnect')));
    await until(() => shown('Trust & connect'), 'the host key question of the other address');
    await tester.tap(find.text('Trust & connect'));
    await until(() => container.read(sftpSessionProvider).isConnected, 'the other server');
    const question = 'Is this still the right server?';
    await save();
    await until(() => shown(question), 'the question');
    await shot('moved');
    await tester.tap(find.text('Cancel'));
    await until(() => !shown(question), 'the question to close');
    expect(file.readAsStringSync(), contains('port = 443'));
    expect(tester.widget<TextEditorField>(editor).controller.text, 'port = 8443\n');
    await save();
    await until(() => shown(question), 'the question again');
    await tester.tap(find.text('Use this server'));
    await until(() => find.widgetWithText(Pill, 'Modified').evaluate().isEmpty, 'the save there');
    expect(file.readAsStringSync(), 'port = 8443\n');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await until(() => editor.evaluate().isEmpty, 'the editor to close');

    // Narrow, in the light.
    await tester.binding.setSurfaceSize(const Size(420, 800));
    await tester.pump(const Duration(milliseconds: 300));
    final entry = FileEntry(name: 'app.conf', path: file.path, isDirectory: false);
    unawaited(showTextEditor(rootNavigatorKey.currentContext!, const LocalFileSource(), entry));
    await until(() => editor.evaluate().isNotEmpty, 'the narrow editor');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    await shot('narrow');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    await relay.close();
    await env.dispose();
    await sshd.dispose();
    dir.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
