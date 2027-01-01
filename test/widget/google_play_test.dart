import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/app.dart';
import 'package:handu_link/features/updates/update_model.dart';
import 'package:handu_link/features/updates/update_providers.dart';
import 'package:handu_link/features/updates/update_service.dart';

import '../support/app_harness.dart';

/// Counts every request for GitHub's releases.
class _Counting implements ReleaseSource {
  int asked = 0;

  @override
  Future<ReleaseInfo?> latest() async {
    asked++;
    return ReleaseInfo.fromJson({'tag_name': 'v9.0.0', 'html_url': 'https://github.com/o/r', 'assets': const []});
  }

  @override
  Future<List<ReleaseInfo>> recent({int count = 10}) async {
    asked++;
    return const [];
  }

  @override
  Future<void> download(Uri url, File file, {required int limit, void Function(int received)? onProgress}) async =>
      asked++;

  @override
  Future<String> text(Uri url) async {
    asked++;
    return '';
  }
}

void main() {
  final play = googlePlayProvider.overrideWithValue(true);

  testWidgets('the Google Play build never asks GitHub for releases', (tester) async {
    final source = _Counting();
    final env = await pumpApp(tester, releases: source, overrides: [play]);
    expect(find.textContaining('checks GitHub'), findsNothing);
    final c = ProviderScope.containerOf(tester.element(find.byType(HanduLinkApp)));
    await tester.pump(UpdateController.firstDelay + const Duration(seconds: 1));
    await tester.pump(const Duration(hours: 25));
    await c.read(updateProvider.notifier).check();
    expect(c.read(updateProvider).phase, UpdatePhase.idle);
    expect(await c.read(updateProvider.notifier).install(), isNull);
    expect(source.asked, 0);
    await finish(tester, env);
  });

  for (final size in const [Size(1360, 2400), Size(400, 2400)]) {
    testWidgets('its About page has no updater and no downloads, ${size.width.round()} wide', (tester) async {
      final source = _Counting();
      final env = await pumpApp(
        tester,
        size: size,
        location: '/settings?section=about',
        releases: source,
        overrides: [play],
      );
      await settle(tester);
      expect(find.textContaining('Google Play updates this app'), findsOneWidget);
      expect(find.text('Privacy policy'), findsOneWidget);
      for (final gone in ['Check now', 'Check for new versions', "What's new", 'Downloads and new versions']) {
        expect(find.text(gone), findsNothing);
      }
      expect(source.asked, 0);
      await finish(tester, env);
    });
  }

  test('it is never a kind that can install', () {
    final c = ProviderContainer(overrides: [play]);
    addTearDown(c.dispose);
    expect(c.read(installKindProvider), InstallKind.googlePlay);
    expect(InstallKind.googlePlay.canInstall, isFalse);
  });

  testWidgets('no build looks up how it was installed just to start', (tester) async {
    var looked = 0;
    final env = await pumpApp(
      tester,
      overrides: [
        installKindProvider.overrideWith((ref) {
          looked++;
          return InstallKind.manual;
        }),
      ],
    );
    expect(looked, 0, reason: 'on a Mac it writes beside the app, which can ask for folder access');
    await finish(tester, env);
  });
}
