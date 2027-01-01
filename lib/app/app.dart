import '../features/updates/update_providers.dart';

import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:logging/logging.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../core/errors/app_exception.dart';
import '../core/logging/app_logger.dart';
import '../core/platform/platform_info.dart';
import '../core/utilities/format.dart';
import '../domain/entities/app_settings.dart';
import '../features/ansible/ansible_session.dart';
import '../features/launch/launch_links.dart';
import '../features/port_forwarding/forward_auto_start.dart';
import '../features/settings/app_lock.dart';
import '../core/platform/app_window.dart';
import '../shared/dialogs/app_dialogs.dart';
import '../shared/shell/window_frame.dart';
import '../features/terminal/background_sessions.dart';
import '../features/terminal/history/history_providers.dart';
import '../features/terminal/workspace_controller.dart';
import 'configuration/app_identity.dart';
import 'providers.dart';
import 'router.dart';
import 'theme/app_theme.dart';
import 'unsaved_edits.dart';

final _log = Logger('app');

class HanduLinkApp extends ConsumerStatefulWidget {
  const HanduLinkApp({super.key, required this.initialLocation, this.restoreWorkspace = false});
  final String initialLocation;
  final bool restoreWorkspace;

  @override
  ConsumerState<HanduLinkApp> createState() => _HanduLinkAppState();
}

class _HanduLinkAppState extends ConsumerState<HanduLinkApp> {
  late final GoRouter _router = buildRouter(initialLocation: widget.initialLocation);
  late final _autoStart = ForwardAutoStarter(
    rules: () => ref.read(forwardRepositoryProvider).getAll(),
    service: () => ref.read(forwardingServiceProvider),
    openedForTerminal: (c) => ref.read(connectionManagerProvider).openedForTerminal(c),
  );
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    ref.read(backgroundSessionsProvider);
    ref.read(retentionServiceProvider).start();
    // Typed command history keeps to its retention settings.
    unawaited(pruneCommandHistoryAtStart(ref));
    // The first check waits a minute after start, and runs only when the
    // setting is on (Settings → About → Updates).
    ref.read(updateProvider.notifier).start();
    _lifecycle = AppLifecycleListener(
      onExitRequested: _onExitRequested,
      // Android may end an app in the background without another word.
      onHide: () => unawaited(ref.read(transferQueueProvider).flush()),
    );
    unawaited(_restoreTransfers());
    if (widget.restoreWorkspace) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        // Wait for unlock so prompts are not hidden behind the lock screen.
        await _unlocked();
        if (!mounted) return;
        try {
          final workspace = ref.read(workspaceProvider.notifier);
          final n = await workspace.restore();
          if (n > 0) _router.go('/terminal');
          final context = rootNavigatorKey.currentContext;
          final lost = workspace.notRestored;
          if (lost.isNotEmpty && context != null && context.mounted) {
            showError(
              context,
              AppException(
                FailureKind.notFound,
                'Could not reopen ${lost.keys.join(', ')}.',
                hint: lost.values.toSet().join(' '),
              ),
            );
          }
        } on Object catch (e) {
          _log.warn('Workspace restore failed', error: e);
        }
      });
    }
  }

  Future<void> _unlocked() async {
    if (!ref.read(appLockProvider).locked) return;
    final unlocked = Completer<void>();
    final watch = ref.listenManual(appLockProvider.select((s) => s.locked), (_, locked) {
      if (!locked && !unlocked.isCompleted) unlocked.complete();
    });
    await unlocked.future;
    watch.close();
  }

  /// Shows the transfers of the last session, and continues those it left
  /// unfinished when the settings say so: once unlocked, as that signs in to
  /// servers.
  Future<void> _restoreTransfers() async {
    final queue = ref.read(transferQueueProvider);
    await queue.restore();
    if (!mounted || !ref.read(settingsProvider).transferResumeAtStart) return;
    await _unlocked();
    if (mounted) queue.continueLastSession();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _autoStart.dispose();
    _router.dispose();
    super.dispose();
  }

  /// The app is closing (window closed, Quit, an update): the window goes at
  /// once, and servers are told the connections are ending, without waiting
  /// for their answer. Only text that is not saved can hold it up.
  Future<AppExitResponse> _onExitRequested() async {
    if (!await _mayLoseEdits()) return AppExitResponse.cancel;
    final took = Stopwatch()..start();
    await AppWindow.hide();
    final manager = ref.read(connectionManagerProvider);
    _log.event('Closing', {'connections': manager.active.length});
    try {
      // Before the connections end: transfers note where they are, to go on
      // from there the next time.
      await ref.read(transferQueueProvider).shutdown().timeout(const Duration(milliseconds: 400));
    } on Object catch (e) {
      _log.warn('Storing transfers did not finish', error: e);
    }
    try {
      // An Ansible run is stopped too: ansible-playbook would otherwise go on
      // without the app's agent and leave hosts half-changed.
      // A tab opened or closed a moment ago may not be saved yet.
      await Future.wait([
        manager.shutdownAll(),
        ref.read(ansibleSessionProvider.notifier).shutdown(),
        ref.read(workspaceProvider.notifier).flush(),
      ]).timeout(const Duration(milliseconds: 600));
    } on Object catch (e) {
      _log.warn('Shutting down did not finish', error: e);
    }
    _log.event('Closed', {'ms': took.elapsedMilliseconds});
    try {
      await AppLogging.file?.flush().timeout(const Duration(milliseconds: 300));
    } on Object {
      // The log is not worth waiting for.
    }
    return AppExitResponse.exit;
  }

  /// Asks before text in an open editor is lost. While the app is locked the
  /// question waits behind the lock, unless nothing can open that lock.
  Future<bool> _mayLoseEdits() async {
    final edits = ref.read(unsavedEditsProvider);
    final context = rootNavigatorKey.currentContext;
    if (edits.isEmpty || context == null || ref.read(appLockProvider).passphraseMissing) return true;
    if (edits.asking.value) return false;
    edits.asking.value = true;
    try {
      return await confirmDialog(
        context,
        title: 'Quit without saving?',
        message: 'Your changes to ${edits.names.map((n) => '"${printable(n)}"').join(', ')} will be lost.',
        confirmLabel: 'Quit without saving',
        destructive: true,
      );
    } finally {
      if (mounted) edits.asking.value = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(activeConnectionsProvider, (_, next) => unawaited(_autoStart.update(next.value ?? const [])));
    ref.listen(
      settingsProvider.select((s) => s.keepLogFile),
      (_, keep) => unawaited(AppLogging.useFile(ref.read(logFileProvider), enabled: keep)),
    );
    ref.listen(settingsSaveFailureProvider, (_, failure) {
      final context = rootNavigatorKey.currentContext;
      if (failure != null && context != null) showError(context, failure);
    });
    ref.listen<bool>(
      settingsProvider.select((s) => s.systemTitleBar),
      (_, system) => unawaited(AppWindow.setCustomFrame(!system)),
    );
    final settings = ref.watch(settingsProvider);
    final mode = switch (settings.themePreference) {
      ThemePreference.system => ThemeMode.system,
      ThemePreference.dark => ThemeMode.dark,
      ThemePreference.light => ThemeMode.light,
    };
    return ShadcnApp.router(
      title: AppIdentity.name,
      routerConfig: _router,
      debugShowCheckedModeBanner: false,
      theme: AppTheme.build(settings, Brightness.light),
      darkTheme: AppTheme.build(settings, Brightness.dark),
      themeMode: mode,
      // The library enlarges everything by a quarter on phones. Less is
      // enough here and leaves room for host names and the terminal.
      scaling: PlatformInfo.isAndroid ? const AdaptiveScaling(1.1) : AdaptiveScaling.desktop,
      // The opaque focus outline and field borders reach every screen, also
      // those drawn outside MenuHost: the lock screen and the window frame.
      builder: (context, child) => AppComponentThemes(
        child: WindowFrame(
          child: AppLockGate(child: LaunchLinkListener(child: child ?? const SizedBox.shrink())),
        ),
      ),
    );
  }
}
