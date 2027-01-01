import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/domain/services/ssh_key_codec.dart';
import 'package:handu_link/shared/widgets/common.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../support/app_harness.dart';
import '../support/fonts.dart';

void main() {
  setUpAll(loadAppFonts);

  Finder action(String tooltip) => find.byWidgetPredicate((w) => w is IconAction && w.tooltip == tooltip);
  const old = 'SHA256:ohD8VZEXGWo6Ez8GSEJQ9WpafgLFsOfLOtGGQCQo6Og';

  for (final (name, size) in [('desktop', const Size(1280, 800)), ('phone', const Size(390, 844))]) {
    testWidgets('$name: replacing a key shows both fingerprints and asks', (tester) async {
      final fresh = (await tester.runAsync(() => SshKeyCodec.generate(KeyAlgorithmChoice.ed25519)))!.info;
      final env = await pumpApp(
        tester,
        size: size,
        location: '/known-hosts',
        before: (env) => env.knownHosts.add(
          KnownHost(
            id: 'k',
            hostPattern: '[web.example.com]:2222',
            keyType: 'ssh-ed25519',
            fingerprint: old,
            createdAt: DateTime(2026),
          ),
        ),
      );
      await settle(tester);
      expectNoOverflow(tester);

      await tester.tap(action('Replace key'));
      await settle(tester);
      expect(find.text('Replace host key'), findsOneWidget);
      expect(find.text('web.example.com'), findsOneWidget);
      expect(find.text('2222'), findsOneWidget);

      // A mistake is said, and nothing changes.
      await tester.tap(find.text('Continue'));
      await settle(tester);
      expect(find.text('Paste the public host key of the server.'), findsOneWidget);

      await tester.enterText(find.byType(TextField).last, fresh.publicKey);
      await tester.tap(find.text('Continue'));
      await settle(tester);
      expect(find.text('Replace the trusted key?'), findsOneWidget);
      expect(find.text(old), findsWidgets);
      expect(find.text(fresh.fingerprint), findsOneWidget);
      expectNoOverflow(tester);
      expect((await env.knownHosts.getAll()).single.fingerprint, old, reason: 'not before the user agrees');

      await tester.tap(find.widgetWithText(DestructiveButton, 'Replace key'));
      await settle(tester);
      final entry = (await env.knownHosts.getAll()).single;
      expect(entry.fingerprint, fresh.fingerprint);
      expect(entry.hostPattern, '[web.example.com]:2222');
      await finish(tester, env);
    });

    testWidgets('$name: adding a key, then revoking it', (tester) async {
      final key = (await tester.runAsync(() => SshKeyCodec.generate(KeyAlgorithmChoice.ed25519)))!.info;
      final env = await pumpApp(tester, size: size, location: '/known-hosts');
      await settle(tester);
      await tester.tap(find.text('Add key'));
      await settle(tester);
      final inputs = find.byType(TextField);
      final count = inputs.evaluate().length;
      await tester.enterText(inputs.at(count - 3), 'db.example.com');
      await tester.enterText(inputs.at(count - 1), key.publicKey);
      await tester.tap(find.text('Continue'));
      await settle(tester);
      expect(find.text('Trust this key?'), findsOneWidget);
      await tester.tap(find.text('Trust key'));
      await settle(tester);
      expect((await env.knownHosts.getAll()).single.hostPattern, 'db.example.com');

      await tester.tap(action('Mark as revoked'));
      await settle(tester);
      await tester.tap(find.text('Revoke'));
      await settle(tester);
      expect((await env.knownHosts.getAll()).single.revoked, isTrue);
      expect(find.text('Revoked'), findsOneWidget);
      expectNoOverflow(tester);
      await finish(tester, env);
    });
  }
}
