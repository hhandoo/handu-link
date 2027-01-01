import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart';

import '../../../app/providers.dart';
import '../../../app/theme/app_theme.dart';
import '../../../core/errors/app_exception.dart';
import '../../../core/platform/platform_info.dart';
import '../../../core/security/path_guard.dart';
import '../../../core/utilities/format.dart';
import '../../../domain/entities/entities.dart';
import '../../../shared/dialogs/app_dialogs.dart';
import '../../../shared/widgets/app_select.dart';
import '../../../shared/layout.dart';
import '../../../shared/widgets/common.dart';
import '../../settings/app_lock.dart';
import '../file_source.dart';
import '../folder_sync.dart';
import '../lost_servers.dart';
import '../sftp_session.dart';
import '../transfer_queue.dart';
import '../transfer_targets.dart';
import 'file_pane.dart';
import 'folder_compare_dialog.dart';
import 'sftp_editor.dart';
import 'text_diff_dialog.dart';
import 'transfer_conflicts.dart';
import 'transfer_panel.dart';

export '../sftp_session.dart';

class SftpPage extends ConsumerStatefulWidget {
  const SftpPage({super.key, this.initialServerId, this.initialSshProfileId});

  /// A saved SFTP server to open.
  final String? initialServerId;

  /// A saved SSH connection to browse files on, without saving an SFTP
  /// server: optional reuse of the SSH settings, nothing is created.
  final String? initialSshProfileId;

  @override
  ConsumerState<SftpPage> createState() => _SftpPageState();

  /// How often the panes are read again while transfers keep finishing.
  static const refreshEvery = Duration(milliseconds: 400);
}

class _SftpPageState extends ConsumerState<SftpPage> {
  final _localKey = GlobalKey<FilePaneState>();
  final _remoteKey = GlobalKey<FilePaneState>();
  static const _home = LocalFileSource();

  /// Phone only: which side is visible.
  bool _showRemote = true;
  int _localRefresh = 0;
  int _remoteRefresh = 0;
  int _uploadsSeen = 0;
  int _downloadsSeen = 0;
  bool _comparing = false;
  bool _localStale = false;
  bool _remoteStale = false;
  Timer? _refreshTimer;
  late final TransferQueue _queue = ref.read(transferQueueProvider);

  /// The local side, and the server it was chosen for. Kept while the server
  /// stays the same, so the pane keeps its folder when the page rebuilds.
  LocalFileSource _local = _home;
  SftpProfile? _localServer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _showFailure();
      _openInitial();
    });
    _useLocalStart(ref.read(sftpSessionProvider).server);
    ref.listenManual(sftpSessionProvider, (_, next) {
      setState(() => _useLocalStart(next.server));
      _showFailure();
    });
    ref.listenManual<SyncProgress?>(folderSyncProvider, _onSync);
    // Set now, not on first use: the first notification may be a completion.
    _uploadsSeen = _queue.uploadsCompleted;
    _downloadsSeen = _queue.downloadsCompleted;
    _queue.addListener(_onQueue);
  }

  @override
  void didUpdateWidget(SftpPage old) {
    super.didUpdateWidget(old);
    if (_initialChoice(widget) == _initialChoice(old)) return;
    // Not during the build: connecting changes what the page watches.
    WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? _openInitial() : null);
  }

  /// Opens what the page was asked to show. Asked of the connection, not of
  /// what is chosen: the last server stays chosen after it is disconnected.
  void _openInitial() {
    final choice = _initialChoice(widget);
    if (choice != null && !ref.read(sftpSessionProvider.notifier).isOpen(choice)) _connect(choice);
  }

  /// Says why a connection was not made or was lost, also when that was
  /// while another page was open.
  void _showFailure() {
    final failure = ref.read(sftpSessionProvider.notifier).takeFailure();
    if (failure == null) return;
    void show() {
      if (mounted) showError(context, failure.error, title: failure.title);
    }

    final lost = failure.lost;
    if (lost == null) {
      show();
    } else {
      ref.read(lostServersProvider).lost(lost, show);
    }
  }

  static String? _initialChoice(SftpPage w) => w.initialServerId != null
      ? 'sftp:${w.initialServerId}'
      : (w.initialSshProfileId != null ? 'ssh:${w.initialSshProfileId}' : null);

  /// Chooses the local side for [server]: its local start folder when it has
  /// one. Nothing is read from disk here: the pane checks that the folder
  /// exists when it opens it, and falls back to the home folder.
  void _useLocalStart(SftpProfile? server) {
    if (identical(server, _localServer)) return;
    _localServer = server;
    final path = server?.localPath.trim() ?? '';
    // Never touched: on Windows, looking at a network path sends the user's
    // sign-in to that host.
    final network = PathGuard.isNetworkPath(path);
    if (network) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) showInfo(context, 'The local start folder is a network path, so the home folder is shown.');
      });
    }
    _local = path.isEmpty || network ? _home : LocalFileSource(startPath: path);
  }

  @override
  void dispose() {
    _queue.removeListener(_onQueue);
    _refreshTimer?.cancel();
    super.dispose();
  }

  /// A finished upload changes the remote side and a finished download the
  /// local one, so only that pane is read again. Many small files can finish
  /// many times a second: while transfers run, the panes are read at most
  /// every [SftpPage.refreshEvery], and at once when the last one ends.
  void _onQueue() {
    if (_queue.uploadsCompleted != _uploadsSeen) {
      _uploadsSeen = _queue.uploadsCompleted;
      _remoteStale = true;
    }
    if (_queue.downloadsCompleted != _downloadsSeen) {
      _downloadsSeen = _queue.downloadsCompleted;
      _localStale = true;
    }
    if (!_localStale && !_remoteStale) return;
    if (_queue.activeCount == 0) {
      _refreshPanes();
    } else {
      _refreshTimer ??= Timer(SftpPage.refreshEvery, _refreshPanes);
    }
  }

  void _refreshPanes() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
    if (!mounted || (!_localStale && !_remoteStale)) return;
    setState(() {
      if (_localStale) _localRefresh++;
      if (_remoteStale) _remoteRefresh++;
      _localStale = _remoteStale = false;
    });
  }

  /// Folders made and files deleted are in no transfer, so both sides are
  /// read again when a synchronisation ends.
  void _onSync(SyncProgress? before, SyncProgress? now) {
    if (now == null || now.running || before == null || !before.running) return;
    _localStale = _remoteStale = true;
    _refreshPanes();
    if (_comparing) return;
    final notice = syncSummary(now);
    if (now.failed == 0 && now.notDeleted == null) {
      now.stopped ? showInfo(context, notice) : showSuccess(context, notice);
      ref.read(folderSyncProvider.notifier).dismiss();
    } else {
      showWarning(context, notice, hint: 'Open "Compare folders" to see what was left.');
    }
  }

  /// Compares the folders on show, or shows the synchronisation under way.
  Future<void> _compareFolders() async {
    final s = ref.read(sftpSessionProvider);
    final localDir = _localKey.currentState?.currentDir, remoteDir = _remoteKey.currentState?.currentDir;
    if (s.connection == null || s.source == null || localDir == null || remoteDir == null) {
      return showInfo(context, 'Open a folder on both sides first.');
    }
    _comparing = true;
    await showFolderCompare(
      context,
      CompareRequest(
        local: _local,
        localRoot: localDir,
        remote: s.source!,
        remoteRoot: remoteDir,
        connection: s.connection!,
        where: s.label,
      ),
    );
    _comparing = false;
  }

  /// Compares [e] with the file selected in the other pane, or else with the
  /// one of the same name in its folder.
  Future<void> _compareFile(FileEntry e, {required bool remote}) async {
    final source = ref.read(sftpSessionProvider).source;
    final pane = (remote ? _localKey : _remoteKey).currentState;
    final dir = pane?.currentDir;
    if (source == null || pane == null || dir == null) return showInfo(context, 'Connect to a server first.');
    final FileSource there = remote ? _local : source;
    final chosen = pane.selection;
    final String? other = await guarded(context, () async {
      if (chosen.length == 1 && !chosen.single.isDirectory) return chosen.single.path;
      final path = remote ? PathGuard.child(dir, e.name) : p.posix.join(dir, e.name);
      return await there.exists(path) ? path : '';
    }, errorTitle: 'Could not compare');
    if (other == null || !mounted) return;
    if (other.isEmpty) {
      return showInfo(
        context,
        'There is no "${printable(e.name)}" in the folder on ${remote ? thisDevice : 'the server'}. '
        'Select the file there to compare it with.',
      );
    }
    await showTextDiff(
      context,
      local: _local,
      localPath: remote ? other : e.path,
      remote: source,
      remotePath: remote ? e.path : other,
    );
  }

  void _connect(String choice) => unawaited(ref.read(sftpSessionProvider.notifier).open(choice));

  void _disconnect() => unawaited(ref.read(sftpSessionProvider.notifier).disconnect());

  Future<void> _openTerminal(String folder) async {
    await ref.read(sftpSessionProvider.notifier).openTerminal(folder);
    if (mounted) context.go('/terminal');
  }

  /// Looking at what is there already can fail (no permission, connection
  /// lost): said, rather than nothing happening.
  Future<T?> _transfer<T>(Future<T> Function() start) =>
      guarded(context, start, errorTitle: 'Could not start the transfer');

  /// Applies the server's "file already exists" choice: which entries to
  /// transfer under which names, or null when the user cancels.
  Future<TransferTargets?> _resolveConflicts(
    List<FileEntry> entries,
    FileSource dest,
    String dir, {
    required bool namesFromServer,
  }) async {
    final policy =
        ref.read(sftpSessionProvider).server?.conflictPolicy ?? ref.read(settingsProvider).sftpConflictPolicy;
    final plan = await chooseTransferTargets(
      entries,
      dest,
      dir,
      policy: policy,
      namesFromServer: namesFromServer,
      resolve: (conflicts) async => !mounted
          ? null
          : await askTransferConflicts(
              context,
              conflicts,
              place: 'in ${printable(dir)} on ${namesFromServer ? thisDevice : 'the server'}',
            ),
    );
    if (plan == null) return null;
    final refusal = plan.refusal;
    if (refusal != null && mounted) showError(context, refusal);
    if (plan.skipped > 0 && mounted) showInfo(context, 'Skipped ${plural(plan.skipped, 'existing item')}.');
    return plan;
  }

  Future<void> _upload(List<FileEntry> entries) =>
      _uploadTo(ref.read(sftpSessionProvider), _remoteKey.currentState?.currentDir, entries);

  Future<void> _uploadTo(SftpSessionState s, String? dir, List<FileEntry> entries) async {
    final conn = s.connection;
    if (conn == null || s.source == null || dir == null) return showInfo(context, 'Connect to a server first.');
    // Before waiting: the user may have left the page by the time the names
    // are checked, and the transfer starts all the same.
    final preserveTimestamps = s.server?.preserveTimestamps ?? ref.read(settingsProvider).sftpPreserveTimestamps;
    final plan = await _transfer(() => _resolveConflicts(entries, s.source!, dir, namesFromServer: false));
    if (plan == null) return;
    for (final (e, name) in plan.targets) {
      _queue.enqueue(
        direction: TransferDirection.upload,
        localPath: e.path,
        remotePath: p.posix.join(dir, name),
        isDirectory: e.isDirectory,
        connection: conn,
        conflict: plan.conflictFor(e),
        preserveTimestamps: preserveTimestamps,
      );
    }
  }

  Future<void> _download(List<FileEntry> entries) async {
    final s = ref.read(sftpSessionProvider);
    final conn = s.connection;
    final dir = _localKey.currentState?.currentDir;
    if (conn == null || dir == null) return;
    final preserveTimestamps = s.server?.preserveTimestamps ?? ref.read(settingsProvider).sftpPreserveTimestamps;
    // Names come from the server: each is checked before anything here is
    // looked at.
    final plan = await _transfer(() => _resolveConflicts(entries, _local, dir, namesFromServer: true));
    if (plan == null) return;
    for (final (e, name) in plan.targets) {
      final String localPath;
      try {
        localPath = PathGuard.child(dir, name);
      } on AppException catch (err) {
        if (mounted) showError(context, err);
        continue;
      }
      _queue.enqueue(
        direction: TransferDirection.download,
        localPath: localPath,
        remotePath: e.path,
        isDirectory: e.isDirectory,
        connection: conn,
        conflict: plan.conflictFor(e),
        preserveTimestamps: preserveTimestamps,
      );
    }
  }

  Future<void> _osDrop(List<String> paths, String remoteDir) async {
    if (ref.read(appLockProvider).locked) return;
    // Where it was dropped, whatever the pane shows once the files were
    // looked at.
    final session = ref.read(sftpSessionProvider);
    final entries = <FileEntry>[];
    for (final path in paths) {
      final type = await FileSystemEntity.type(path);
      if (type == FileSystemEntityType.notFound) continue;
      entries.add(FileEntry(name: p.basename(path), path: path, isDirectory: type == FileSystemEntityType.directory));
    }
    if (entries.isNotEmpty && mounted) await _uploadTo(session, remoteDir, entries);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = ref.watch(sftpSessionProvider);
    final servers = ref.watch(sftpProfilesProvider).value ?? const <SftpProfile>[];
    final sshProfiles = ref.watch(connectionsProvider).value ?? const <ConnectionProfile>[];
    final connected = session.isConnected;
    final connecting = session.connecting;
    final settings = ref.watch(settingsProvider);
    final localPane = FilePane(
      key: _localKey,
      title: 'Local',
      source: _local,
      transferLabel: 'Upload',
      refreshToken: _localRefresh,
      onTransfer: _upload,
      onReceive: _download,
      onCompareFile: connected ? (e) => _compareFile(e, remote: false) : null,
      initialShowHidden: settings.localShowHiddenFiles,
      onShowHiddenChanged: (show) =>
          unawaited(ref.read(settingsProvider.notifier).update((s) => s.copyWith(localShowHiddenFiles: show))),
    );
    final remotePane = FilePane(
      key: _remoteKey,
      title: 'Remote',
      titleDetail: session.label,
      source: connected ? session.source : null,
      whenNotConnected: session.choice != null
          ? (connecting ? 'Its files appear here once it is connected.' : 'Reconnect above, or choose another server.')
          : servers.isEmpty
          ? 'Add an SFTP connection above, or choose Browse files on an SSH connection.'
          : null,
      transferLabel: 'Download',
      refreshToken: _remoteRefresh,
      onTransfer: _download,
      onReceive: _upload,
      onCompareFile: (e) => _compareFile(e, remote: true),
      onOsDrop: PlatformInfo.isAndroid ? null : _osDrop,
      initialShowHidden: session.server?.showHiddenFiles ?? settings.sftpShowHiddenFiles,
      onOpenTerminal: _openTerminal,
    );
    // Belongs to a server: an SSH connection browsed here carries its
    // environment's rail, as its terminals do. SFTP servers have none.
    final environment = ref.watch(connectionEnvironmentProvider(session.sshProfileId));
    final remoteSide = environment == EnvironmentTag.none
        ? remotePane
        : Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              EnvironmentRail(environment: environment),
              Expanded(child: remotePane),
            ],
          );
    // Saved SFTP servers; an SSH connection appears only while it is being
    // browsed, as it was opened from the SSH side.
    final options = [
      for (final s in servers) 'sftp:${s.id}',
      if (session.sshProfileId != null) 'ssh:${session.sshProfileId}',
    ];
    final chooser = AppSelect<String>(
      value: session.choice,
      options: options,
      placeholder: servers.isEmpty ? 'No saved SFTP connections' : 'Choose an SFTP connection',
      label: (choice) {
        if (choice.startsWith('ssh:')) {
          final p = sshProfiles.where((p) => 'ssh:${p.id}' == choice).firstOrNull;
          return '${p?.name ?? session.label ?? 'SSH connection'} over SSH';
        }
        final s = servers.where((s) => 'sftp:${s.id}' == choice).firstOrNull;
        return s?.name ?? 'Server no longer saved';
      },
      icon: (choice) => Icon(
        choice.startsWith('ssh:') ? LucideIcons.squareTerminal : LucideIcons.hardDrive,
        size: 14,
        color: theme.colorScheme.mutedForeground,
      ),
      onChanged: (choice) {
        if (choice != null) _connect(choice);
      },
    );
    final manage = IconAction(
      icon: LucideIcons.listTree,
      tooltip: 'Manage SFTP connections',
      onPressed: () => context.go('/sftp/servers'),
    );
    final add = IconAction(
      icon: LucideIcons.plus,
      tooltip: 'New SFTP connection',
      onPressed: () async {
        final created = await showSftpEditor(context, ref);
        if (created != null && mounted) _connect('sftp:${created.id}');
      },
    );

    final compare = IconAction(
      icon: LucideIcons.folderSync,
      tooltip: 'Compare folders',
      onPressed: connected ? () => unawaited(_compareFolders()) : null,
    );

    if (Layout.isPhone(context)) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.sm, Space.sm),
            child: Row(
              children: [
                Expanded(child: chooser),
                const SizedBox(width: Space.sm),
                if (connecting) ...[
                  const Padding(padding: EdgeInsets.all(Space.sm), child: CircularProgressIndicator(size: 18)),
                  IconAction(icon: LucideIcons.x, tooltip: 'Cancel connecting', onPressed: _disconnect),
                ] else if (connected) ...[
                  compare,
                  IconAction(icon: LucideIcons.unplug, tooltip: 'Disconnect', onPressed: _disconnect),
                ] else if (session.choice != null)
                  IconAction(
                    icon: LucideIcons.refreshCw,
                    tooltip: 'Reconnect',
                    onPressed: () => _connect(session.choice!),
                  ),
                add,
              ],
            ),
          ),
          _SideSwitch(remote: _showRemote, onChanged: (v) => setState(() => _showRemote = v)),
          Expanded(
            // Both sides stay alive: transfers need the folder of each.
            child: IndexedStack(index: _showRemote ? 1 : 0, sizing: StackFit.expand, children: [localPane, remoteSide]),
          ),
          const TransferPanel(),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: Space.sm),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: theme.colorScheme.border)),
          ),
          child: LayoutBuilder(
            builder: (context, box) => Row(
              children: [
                SizedBox(width: 320, child: chooser),
                const SizedBox(width: Space.xs),
                add,
                manage,
                const SizedBox(width: Space.md),
                if (connecting) ...[
                  const CircularProgressIndicator(size: 14),
                  const SizedBox(width: Space.sm),
                  const Text('Connecting…', style: TextStyle(fontSize: 14)),
                  const SizedBox(width: Space.md),
                  OutlineButton(size: ButtonSize.small, onPressed: _disconnect, child: const Text('Cancel')),
                ] else if (connected) ...[
                  Expanded(
                    child: Row(
                      children: [
                        const StatusDot(color: StatusColors.online, size: 7, semanticLabel: 'Connected'),
                        const SizedBox(width: Space.sm),
                        Flexible(
                          child: Text(
                            session.connection!.target.address,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: monoFont,
                              fontSize: 12,
                              color: theme.colorScheme.mutedForeground,
                            ),
                          ),
                        ),
                        const SizedBox(width: Space.sm),
                        OutlineButton(size: ButtonSize.small, onPressed: _disconnect, child: const Text('Disconnect')),
                        const SizedBox(width: Space.xs),
                        compare,
                      ],
                    ),
                  ),
                ] else if (session.choice != null)
                  OutlineButton(
                    size: ButtonSize.small,
                    onPressed: () => _connect(session.choice!),
                    child: const Text('Reconnect'),
                  ),
                const SizedBox(width: Space.lg),
                // Only where the address keeps enough room beside it.
                if (connected && box.maxWidth >= 1000)
                  const Text('Drag files between the panes, or in from your file manager').xSmall().muted(),
              ],
            ),
          ),
        ),
        Expanded(
          child: ResizablePanel.horizontal(
            children: [
              ResizablePane.flex(child: localPane),
              ResizablePane.flex(child: remoteSide),
            ],
          ),
        ),
        const TransferPanel(),
      ],
    );
  }
}

/// "This phone | Server" for screens with room for one file list.
class _SideSwitch extends StatelessWidget {
  const _SideSwitch({required this.remote, required this.onChanged});
  final bool remote;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget side(String label, IconData icon, {required bool value}) {
      final selected = remote == value;
      final color = selected ? cs.foreground : cs.mutedForeground;
      return Expanded(
        // Reached with Tab and chosen with Enter or Space, with a focus ring.
        child: PressableRow(
          label: label,
          selected: selected,
          borderRadius: BorderRadius.zero,
          onPressed: () => onChanged(value),
          builder: (context, _) => Container(
            height: 42,
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: selected ? cs.primary : cs.border, width: selected ? 2 : 1),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 15, color: color),
                const SizedBox(width: Space.sm),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: TypeScale.body,
                    color: color,
                    fontWeight: selected ? FontWeight.w600 : null,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Row(
      children: [
        side(PlatformInfo.isAndroid ? 'This phone' : 'Local', LucideIcons.smartphone, value: false),
        side('Server', LucideIcons.server, value: true),
      ],
    );
  }
}
