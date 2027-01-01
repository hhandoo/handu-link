import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/features/ssh/ssh_interaction.dart';
import 'package:handu_link/features/ssh/ui/dialog_ssh_interaction.dart';

import 'package:shadcn_flutter/shadcn_flutter.dart' show TextField;

import '../support/app_harness.dart';
import '../support/fonts.dart';

void main() {
  setUpAll(loadAppFonts);

  Future<void> prompt(WidgetTester tester, PromptTarget target, String expected) async {
    final env = await pumpApp(tester);
    final answer = DialogSshInteraction(rootNavigatorKey).requestPassword(target, retry: true);
    await settle(tester);
    expect(find.text(expected), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(await answer, isNull);
    await finish(tester, env);
  }

  testWidgets('saving a password that other servers share says so', (tester) async {
    await prompt(
      tester,
      const PromptTarget(host: 'a.example', port: 22, username: 'me', label: 'server A', savedPassword: 'ops'),
      'Update the saved password "ops" for every server that uses it',
    );
  });

  testWidgets('a password not saved before is saved in the keychain', (tester) async {
    await prompt(
      tester,
      const PromptTarget(host: 'a.example', port: 22, username: 'me', label: 'server A'),
      'Save in the system credential store',
    );
  });

  testWidgets('nothing to save it in: no checkbox, and the reason for asking', (tester) async {
    final env = await pumpApp(tester);
    final ui = DialogSshInteraction(rootNavigatorKey);
    const target = PromptTarget(
      host: 'a.example',
      port: 22,
      username: 'me',
      label: 'server A',
      canSave: false,
      note: 'The server accepted the key and also asks for a password.',
    );
    final answer = ui.requestPassword(target);
    await settle(tester);
    expect(find.text(target.note!), findsOneWidget);
    expect(find.textContaining('credential store'), findsNothing);
    await tester.enterText(find.byType(TextField).last, 'pw');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect((await answer)?.value, 'pw');
    expect((await answer)?.remember, isFalse);

    ui.secretNotSaved('The password for server A was not saved. The keyring is locked.');
    await settle(tester);
    expect(find.textContaining('was not saved'), findsOneWidget);
    await finish(tester, env);
  });
}
