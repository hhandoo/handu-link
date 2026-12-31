import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/app/providers.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/domain/interfaces/repositories.dart';

import '../support/test_env.dart';

/// Settings are read tolerantly but never less safely, and a change that is
/// not saved does not stay on the screen.
void main() {
  late _Store store;
  setUp(() => store = _Store());

  group('reading', () {
    test('settings that are not JSON keep the lock on and unknown host keys refused', () async {
      store.values[settingsKey] = '{"appLockEnabled": true, "themePref';
      final s = await SettingsController.load(store);
      expect(s.appLockEnabled, isTrue);
      expect(s.hostKeyPolicy, HostKeyPolicy.strict);
      expect(store.values[unreadableSettingsKey], store.values[settingsKey], reason: 'nothing is lost');
    });

    test('they are not tighter than the text plainly says', () async {
      store.values[settingsKey] = '{"hostKeyPolicy":"ask","appLockEnabled":false,"x';
      final s = await SettingsController.load(store);
      expect((s.appLockEnabled, s.hostKeyPolicy), (false, HostKeyPolicy.ask));
    });

    test('a JSON document that is not settings is damage too', () async {
      store.values[settingsKey] = '[]';
      expect((await SettingsController.load(store)).appLockEnabled, isTrue);
    });

    test('one bad value keeps the others and a copy of the text', () async {
      final raw = jsonEncode({...const AppSettings(defaultPort: 2200).toJson(), 'recordActivity': 'yes'});
      store.values[settingsKey] = raw;
      expect((await SettingsController.load(store)).defaultPort, 2200);
      expect(store.values[unreadableSettingsKey], raw);
    });

    test('a copy that cannot be written does not stop the start', () async {
      store.values[settingsKey] = 'x';
      store.failing = true;
      expect((await SettingsController.load(store)).appLockEnabled, isTrue);
    });

    test('readable settings leave no copy', () async {
      store.values[settingsKey] = jsonEncode(const AppSettings().toJson());
      await SettingsController.load(store);
      expect(store.values, hasLength(1));
    });
  });

  group('saving', () {
    late ProviderContainer c;
    setUp(() {
      c = ProviderContainer(overrides: [settingsRepositoryProvider.overrideWithValue(store)]);
      addTearDown(c.dispose);
    });
    AppSettings stored() => AppSettings.fromJson(jsonDecode(store.values[settingsKey]!) as Map<String, Object?>);

    test('a change that cannot be saved is taken back and reported', () async {
      store.failing = true;
      final done = c.read(settingsProvider.notifier).update((s) => s.copyWith(defaultPort: 2200));
      expect(c.read(settingsProvider).defaultPort, 2200, reason: 'it shows at once');
      expect(await done, isFalse);
      expect(c.read(settingsProvider).defaultPort, 22);
      expect(c.read(settingsSaveFailureProvider)?.message, contains('could not be saved'));
    });

    test('changes made while another is written are saved in order, without the one that failed', () async {
      final settings = c.read(settingsProvider.notifier);
      store.gate = Completer();
      final first = settings.update((s) => s.copyWith(defaultPort: 2200));
      final second = settings.update((s) => s.copyWith(checkForUpdates: false));
      await pumpEventQueue();
      store.failing = true;
      store.gate!.complete();
      expect(await first, isFalse);
      store.failing = false;
      expect(await second, isTrue);
      expect((stored().defaultPort, stored().checkForUpdates), (22, false));
      expect(c.read(settingsProvider).toJson(), stored().toJson());
    });
  });

  test('the real store reads back what was saved', () async {
    final env = TestEnv();
    addTearDown(env.dispose);
    final c = ProviderContainer(overrides: [settingsRepositoryProvider.overrideWithValue(env.settings)]);
    addTearDown(c.dispose);
    expect(await c.read(settingsProvider.notifier).update((s) => s.copyWith(autoLockMinutes: 0)), isTrue);
    expect((await SettingsController.load(env.settings)).autoLockMinutes, 0);
  });
}

class _Store implements SettingsRepository {
  final values = <String, String>{};
  bool failing = false;
  Completer<void>? gate;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    await gate?.future;
    // One turn, so that a test can act between two writes.
    if (failing) throw StateError('disk full');
    values[key] = value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
