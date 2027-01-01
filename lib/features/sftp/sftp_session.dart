import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logging/logging.dart';

import '../../app/providers.dart';
import '../../core/errors/app_exception.dart';
import '../../core/logging/app_logger.dart';
import '../../domain/entities/sftp_profile.dart';
import '../ssh/ssh_connection.dart';
import '../ssh/ssh_connector.dart';
import '../ssh/ssh_target.dart';
import '../terminal/workspace_controller.dart';
import 'file_operations.dart';
import 'file_source.dart';
import 'folder_sync.dart';
import 'remote_fs.dart';

final _log = Logger('sftp.session');

/// What the file browser is connected to.
class SftpSessionState {
  const SftpSessionState({
    this.serverId,
    this.sshProfileId,
    this.server,
    this.label,
    this.connection,
    this.source,
    this.connecting = false,
  });

  /// The saved SFTP server on show.
  final String? serverId;

  /// Or a saved SSH connection browsed without an SFTP record.
  final String? sshProfileId;

  /// The SFTP server's settings, for start folders and transfer options.
  final SftpProfile? server;
  final String? label;
  final SshConnection? connection;
  final RemoteFileSource? source;
  final bool connecting;

  /// Identifies what is chosen, for the chooser: `sftp:<id>` or `ssh:<id>`.
  String? get choice => serverId != null ? 'sftp:$serverId' : (sshProfileId != null ? 'ssh:$sshProfileId' : null);

  bool get isConnected => connection?.isConnected ?? false;

  SftpSessionState disconnected({bool connecting = false}) => SftpSessionState(
    serverId: serverId,
    sshProfileId: sshProfileId,
    server: server,
    label: label,
    connecting: connecting,
  );
}

/// Why the file browser has no connection; [lost] is the address of the
/// server when it had one.
typedef SftpFailure = ({AppException error, String title, String? lost});

/// Opens, watches and closes the file browser's connection. It outlives the
/// page, so leaving the page keeps the connection, and a connection lost
/// meanwhile is noticed.
class SftpSessionController extends Notifier<SftpSessionState> {
  SftpSessionController([this._initial = const SftpSessionState()]);
  final SftpSessionState _initial;

  /// Counts [open] and [disconnect]: only the latest may change the state.
  int _attempt = 0;
  ConnectCancellation? _connecting;
  SftpFailure? _failure;

  @override
  SftpSessionState build() {
    ref.onDispose(() => _connecting?.cancel());
    return _initial;
  }

  /// What went wrong since this was last asked, for the page to show. Kept
  /// until then: the connection can be lost while another page is open.
  SftpFailure? takeFailure() {
    final f = _failure;
    _failure = null;
    return f;
  }

  /// Whether [choice] is open or being opened, so there is nothing to do.
  bool isOpen(String choice) => state.choice == choice && (state.connecting || state.isConnected);

  /// Connects to `sftp:<id>` (a saved SFTP server) or `ssh:<id>` (browsing
  /// a saved SSH connection). An SFTP server gets a connection of its own;
  /// an SSH connection shares the one its terminals use. A connection still
  /// being opened is given up: the last choice wins.
  Future<void> open(String choice) async {
    final sep = choice.indexOf(':');
    if (sep < 0) return;
    final ssh = choice.substring(0, sep) == 'ssh';
    final id = choice.substring(sep + 1);
    _connecting?.cancel();
    final attempt = ++_attempt;
    final cancel = _connecting = ConnectCancellation();
    // About the connection before this one.
    _failure = null;
    bool outdated() => !ref.mounted || attempt != _attempt;

    final before = state;
    state = before.choice == choice
        ? before.disconnected(connecting: true)
        : SftpSessionState(serverId: ssh ? null : id, sshProfileId: ssh ? id : null, connecting: true);
    // Held until the session takes it over; let go on every other way out.
    SshConnection? held;
    try {
      await _letGo(before);
      if (outdated()) return;
      final SshConnection conn;
      SftpProfile? server;
      if (ssh) {
        final profile = await ref.read(connectionRepositoryProvider).getById(id);
        if (outdated()) return;
        if (profile == null) throw AppException(FailureKind.notFound, 'That connection is no longer saved.');
        state = SftpSessionState(sshProfileId: id, label: profile.name, connecting: true);
        final target = await ref.read(workspaceProvider.notifier).targetFor(profile);
        if (outdated()) return;
        conn = await ref
            .read(connectionManagerProvider)
            .shared(target, ref.read(sshInteractionProvider), cancellation: cancel);
      } else {
        server = await ref.read(sftpProfileRepositoryProvider).getById(id);
        if (outdated()) return;
        if (server == null) throw AppException(FailureKind.notFound, 'That SFTP connection is no longer saved.');
        state = SftpSessionState(serverId: id, server: server, label: server.name, connecting: true);
        final target = await ref.read(targetResolverProvider).resolveSftp(server, ref.read(settingsProvider));
        if (outdated()) return;
        conn = await ref
            .read(connectionManagerProvider)
            .connect(target, ref.read(sshInteractionProvider), cancellation: cancel);
      }
      held = conn..retain();
      if (outdated()) return;
      if (!ssh) await ref.read(sftpProfileRepositoryProvider).recordConnected(id, DateTime.now());
      // A shared connection may still hold a channel the server has ended.
      final sftp = await conn.sftp();
      if (outdated()) return;
      state = SftpSessionState(
        serverId: state.serverId,
        sshProfileId: state.sshProfileId,
        server: server,
        label: state.label,
        connection: conn,
        source: RemoteFileSource(RemoteFs.over(conn, sftp), cacheId: choice, startPath: server?.remotePath ?? ''),
      );
      held = null;
      unawaited(conn.closed.then((error) => _onClosed(conn, error)));
    } on Object catch (e) {
      if (outdated()) return;
      _failure = (error: AppException.from(e), title: 'Could not open SFTP', lost: null);
      state = state.disconnected();
    } finally {
      if (held != null) unawaited(_release(held));
    }
  }

  /// Ends the session, or gives up the one being opened. A delete or move
  /// under way stops after its current step.
  Future<void> disconnect() async {
    _attempt++;
    _connecting?.cancel();
    final before = state;
    state = before.disconnected();
    await _letGo(before);
  }

  void _onClosed(SshConnection conn, AppException? error) {
    if (!ref.mounted || !identical(state.connection, conn)) return;
    if (error != null) _failure = (error: error, title: 'SFTP disconnected', lost: conn.target.address);
    state = state.disconnected();
  }

  Future<void> _letGo(SftpSessionState s) async {
    final conn = s.connection;
    if (conn == null) return;
    final source = s.source;
    if (source != null) ref.read(folderSyncProvider.notifier).leaving(source);
    if (source != null && conn.isConnected) {
      final operations = ref.read(fileOperationsProvider.notifier)..stop(source);
      await operations.idle(source).timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    await _release(conn);
  }

  static Future<void> _release(SshConnection conn) async {
    // Whoever waited for the same shared connection takes hold of it first:
    // the last release closes it.
    await Future<void>.delayed(Duration.zero);
    try {
      await conn.release();
    } on Object catch (e) {
      _log.warn('Could not close the connection', error: e);
    }
  }

  /// Opens a terminal in [folder] on the server being browsed, over a
  /// connection of its own.
  Future<void> openTerminal(String folder) async {
    final s = state;
    final workspace = ref.read(workspaceProvider.notifier);
    final SshTarget target;
    if (s.sshProfileId case final id?) {
      final profile = await ref.read(connectionRepositoryProvider).getById(id);
      if (profile == null) throw AppException(FailureKind.notFound, 'That connection is no longer saved.');
      target = await workspace.targetFor(profile);
    } else if (s.server case final server?) {
      target = await ref.read(targetResolverProvider).resolveSftp(server, ref.read(settingsProvider));
    } else {
      throw AppException(FailureKind.disconnected, 'Connect to a server first.');
    }
    workspace.openTarget(target.copyWith(startFolder: folder));
  }
}

final sftpSessionProvider = NotifierProvider<SftpSessionController, SftpSessionState>(SftpSessionController.new);

/// The saved SFTP server that is open and connected, if any.
final sftpOpenServerProvider = Provider<String?>((ref) {
  final s = ref.watch(sftpSessionProvider);
  return s.isConnected ? s.serverId : null;
});
