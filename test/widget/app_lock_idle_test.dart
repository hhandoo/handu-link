import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/app/router.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/settings/app_lock.dart';
import 'package:handu_link/features/terminal/terminal_session.dart';
import 'package:handu_link/shared/widgets/common.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';
import 'package:xterm2/xterm.dart' show TerminalKey;

import '../support/app_harness.dart';
import '../support/fonts.dart';
import '../support/lock_fakes.dart';
import '../support/test_env.dart';

/// When the app lock counts the user as away: input of every kind starts the
/// period again, output does not, and sleep counts as time.
void main() {
  setUpAll(loadAppFonts);

  void testApp(String name, Future<void> Function(WidgetTester tester) body) =>
      testWidgets(name, body, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  const passphrase = 'open sesame';
  final locked = find.textContaining('is locked');
  ProviderContainer container() => ProviderScope.containerOf(rootNavigatorKey.currentContext!);

  // The wall clock follows the test's own time, plus any time slept.
  late Duration slept;

  /// The app, unlocked, set to lock after [minutes].
  Future<TestEnv> open(WidgetTester tester, {int minutes = 5, String location = '/dashboard'}) async {
    slept = Duration.zero;
    final env = await pumpApp(
      tester,
      location: location,
      settings: AppSettings(appLockEnabled: true, autoLockMinutes: minutes),
      before: (env) => AppLockVault(env.secrets).setPassphrase(passphrase),
      overrides: [lockClockProvider.overrideWithValue(() => tester.binding.clock.now().add(slept))],
    );
    expect(locked, findsOneWidget);
    await tester.enterText(find.byType(TextField).last, passphrase);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
    await settle(tester);
    expect(locked, findsNothing);
    return env;
  }

  Future<void> wait(WidgetTester tester, Duration time) async {
    await tester.pump(time);
    await tester.pump(const Duration(milliseconds: 100));
  }

  testApp('it locks after the period, and 0 minutes never locks', (tester) async {
    var env = await open(tester);
    await wait(tester, const Duration(minutes: 4));
    expect(locked, findsNothing);
    await wait(tester, const Duration(minutes: 1, seconds: 1));
    expect(locked, findsOneWidget);
    await finish(tester, env);

    env = await open(tester, minutes: 0);
    await wait(tester, const Duration(hours: 5));
    expect(locked, findsNothing);
    await finish(tester, env);
  });

  testApp('text from an on-screen keyboard counts as input', (tester) async {
    final env = await open(tester, location: '/connections');
    final field = find.byType(TextField).first;
    await tester.showKeyboard(field);
    for (var i = 0; i < 4; i++) {
      await wait(tester, const Duration(minutes: 2));
      // No key event, as on Android.
      tester.testTextInput.enterText('web$i');
      await tester.pump();
    }
    expect(locked, findsNothing, reason: 'eight minutes of typing');
    await wait(tester, const Duration(minutes: 5, seconds: 1));
    expect(locked, findsOneWidget);
    await finish(tester, env);
  });

  testApp('text typed into a terminal counts as input, what the server prints does not', (tester) async {
    final env = await open(tester);
    final terminal = SessionTerminal(maxLines: 100);
    for (var i = 0; i < 4; i++) {
      await wait(tester, const Duration(minutes: 2));
      i.isEven ? terminal.textInput('x') : terminal.keyInput(TerminalKey.backspace);
    }
    expect(locked, findsNothing);
    for (var i = 0; i < 6; i++) {
      await wait(tester, const Duration(minutes: 1));
      // Asks the terminal to report itself, which it answers unasked.
      terminal.write('output\x1b[c\x1b[6n');
    }
    expect(locked, findsOneWidget);
    await finish(tester, env);
  });

  testApp('after the computer slept through the period, the clock locks it', (tester) async {
    final env = await open(tester);
    slept = const Duration(hours: 8);
    await wait(tester, const Duration(seconds: 31));
    expect(locked, findsOneWidget);
    await finish(tester, env);
  });

  testApp('the first key or click after sleep locks, and reaches nothing', (tester) async {
    var env = await open(tester, location: '/connections');
    slept = const Duration(hours: 8);
    await tester.tapAt(tester.getCenter(find.text('Snippets').first));
    await settle(tester);
    expect(locked, findsOneWidget);
    expect(GoRouter.of(rootNavigatorKey.currentContext!).routerDelegate.currentConfiguration.uri.path, '/connections');
    await finish(tester, env);

    env = await open(tester, location: '/connections');
    await tester.showKeyboard(find.byType(TextField).first);
    await tester.pump();
    final reached = <KeyEvent>[];
    // What had the focus, a terminal say, still has it when the key comes.
    FocusManager.instance.primaryFocus!.onKeyEvent = (_, event) {
      reached.add(event);
      return KeyEventResult.handled;
    };
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA);
    expect(reached, hasLength(1));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
    reached.clear();
    slept = const Duration(hours: 8);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    expect(reached, isEmpty);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(container().read(appLockProvider).locked, isTrue);
    await finish(tester, env);
  });

  testApp('a screen reader can choose an accent colour', (tester) async {
    final env = await pumpApp(tester, location: '/settings?section=appearance', size: const Size(1360, 1400));
    final other = AccentColor.values.firstWhere((a) => a != const AppSettings().accent);
    tester.semantics.tap(find.semantics.byLabel('${other.label} accent'));
    await settle(tester);
    expect(container().read(settingsProvider).accent, other);
    await finish(tester, env);
  });

  testApp('a setting that cannot be saved is changed back, with a message', (tester) async {
    final env = await pumpApp(tester);
    await tester.runAsync(() => env.db.customStatement('DROP TABLE app_settings'));
    await container().read(settingsProvider.notifier).update((s) => s.copyWith(checkForUpdates: false));
    await settle(tester);
    expect(find.textContaining('could not be saved'), findsOneWidget);
    expect(container().read(settingsProvider).checkForUpdates, isTrue);
    await finish(tester, env);
  });

  testApp('turning the lock off while the credential store fails says what is left behind', (tester) async {
    final store = FlakySecretStore();
    final env = await pumpApp(
      tester,
      location: '/settings?section=security',
      size: const Size(1360, 1400),
      settings: const AppSettings(appLockEnabled: true),
      before: (_) => AppLockVault(store.inner).setPassphrase(passphrase),
      overrides: [appLockVaultProvider.overrideWithValue(AppLockVault(store))],
    );
    await tester.enterText(find.byType(TextField).last, passphrase);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
    await settle(tester);
    expect(locked, findsNothing);

    store.failing = true;
    await tester.tap(
      find.descendant(
        of: find.widgetWithText(SettingRow, 'Require a passphrase to use the app'),
        matching: find.byType(Switch),
      ),
    );
    await settle(tester);
    await tester.enterText(find.byType(TextField).last, passphrase);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
    await settle(tester);
    expect(find.textContaining('old passphrase could not be deleted'), findsOneWidget);
    expect(container().read(settingsProvider).appLockEnabled, isFalse);
    await finish(tester, env);
  });
}
