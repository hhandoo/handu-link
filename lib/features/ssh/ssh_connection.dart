import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:logging/logging.dart';

import '../../core/errors/app_exception.dart';
import '../../core/logging/app_logger.dart';
import 'keep_alive.dart';
import 'session_setup_notice.dart';
import 'ssh_target.dart';

final _log = Logger('ssh.connection');

enum SshConnectionState { connected, disconnected }

/// Closes [client] politely, and cuts the socket when that takes too long: on
/// a dead line the last bytes never leave, and the socket would stay open.
void closeClient(SSHClient client) =>
    client.close().timeout(const Duration(seconds: 5)).catchError((Object _) => client.socket.destroy()).ignore();

/// A live, authenticated SSH connection (plus any jump-host connections it
/// tunnels through). Many terminals, SFTP and port forwards can share it;
/// each user calls [retain]/[release].
///
/// Closing the connection closes every channel on it, which is how forwards
/// and SFTP are cleaned up automatically when the server goes away.
class SshConnection {
  SshConnection({
    required this.id,
    required this.target,
    required this.client,
    required this.jumpClients,
    required this.handshakeLatency,
    this.historyId,
    this.hostKeyFingerprint,
    Stream<SessionSetupNotice>? notices,
    this.setupNotices = const [],
    this._environment,
  }) : notices = notices ?? const Stream.empty() {
    client.done.then((_) => _onClosed(null), onError: (Object e) => _onClosed(e));
    _keepAlive = KeepAlive(
      ping: client.ping,
      received: () => switch (client.socket) {
        final CountingSocket s => s.received,
        _ => 0,
      },
      interval: target.keepAlive,
      onLatency: (latency) {
        _latency = latency;
        if (!_latencyController.isClosed) _latencyController.add(latency);
      },
      onDead: _lose,
    );
  }

  final String id;
  final SshTarget target;
  final SSHClient client;
  final List<SSHClient> jumpClients;
  final Duration handshakeLatency;
  final String? historyId;

  /// `SHA256:` fingerprint of the host key the server showed and the user
  /// trusts: tells whether another connection reaches the same server.
  final String? hostKeyFingerprint;
  final DateTime connectedAt = DateTime.now();

  /// Session options the server refused (environment variables, agent
  /// forwarding, a terminal) while a shell was being set up. Only a
  /// connection with session options reports them.
  final Stream<SessionSetupNotice> notices;

  /// Known before any shell opened (agent forwarding asked for, but no
  /// agent here); every shell reports them.
  final List<SessionSetupNotice> setupNotices;

  /// Reads the target's environment variables, secret values included, when
  /// a shell opens. Null when the target sets none.
  final Future<Map<String, String>> Function()? _environment;

  final _stateController = StreamController<SshConnectionState>.broadcast();
  final _latencyController = StreamController<Duration?>.broadcast();
  final _closed = Completer<AppException?>();
  late final KeepAlive _keepAlive;
  Duration? _latency;
  SshConnectionState _state = SshConnectionState.connected;
  final _browsing = _SftpChannel();
  final _transferring = _SftpChannel();
  int _users = 0;
  bool _closing = false;

  SshConnectionState get state => _state;
  Stream<SshConnectionState> get states => _stateController.stream;

  /// Usable now. False from the moment it starts closing, so nobody is
  /// handed a connection that is about to go.
  bool get isConnected => _state == SshConnectionState.connected && !_closing;

  /// Round-trip time of the last keep-alive request; null while one goes
  /// unanswered. With keep-alive off it is measured once, after connecting.
  Duration? get latency => _latency;
  Stream<Duration?> get latencyChanges => _latencyController.stream;

  /// Completes when the connection ends; the value is the error, or null
  /// for a deliberate disconnect.
  Future<AppException?> get closed => _closed.future;

  /// Whether the connection ended because the user asked it to.
  bool get closedByUser => _closing;

  int get users => _users;
  void retain() => _users++;

  /// Drops one user; closes the connection when nobody uses it any more.
  Future<void> release() async {
    _users = (_users - 1).clamp(0, 1 << 30);
    if (_users == 0) await close();
  }

  /// Opens an interactive shell. The target's environment variables are
  /// sent with it (and only with shells: never with the app's own
  /// commands). [onNotice] hears what the server refused while the shell
  /// was being set up.
  Future<SSHSession> openShell({
    required int columns,
    required int rows,
    String term = 'xterm-256color',
    void Function(SessionSetupNotice notice)? onNotice,
  }) async {
    _ensureOpen();
    setupNotices.forEach(onNotice ?? (_) {});
    final subscription = onNotice == null ? null : notices.listen(onNotice);
    try {
      final environment = await _environment?.call();
      return await client.shell(
        pty: SSHPtyConfig(type: term, width: columns, height: rows),
        environment: environment == null || environment.isEmpty ? null : environment,
      );
    } on AppException {
      rethrow;
    } on Object catch (e) {
      throw AppException.from(e, action: 'Opening a shell');
    } finally {
      await subscription?.cancel();
    }
  }

  /// The SFTP channel for browsing, opened when first needed and shared.
  Future<SftpClient> sftp() => _openSftp(_browsing, _transferring);

  /// A second SFTP channel, for file transfers: a long queue of reads and
  /// writes does not hold up browsing, and a fault in one leaves the other.
  /// A server that allows only one session for each connection gets both
  /// over the same.
  Future<SftpClient> transferSftp() => _openSftp(_transferring, _browsing);

  /// How long a server may take to start SFTP.
  static const _sftpLimit = Duration(seconds: 30);

  Future<SftpClient> _openSftp(_SftpChannel channel, _SftpChannel other) {
    _ensureOpen();
    final open = channel.client;
    if (open != null) return open;
    final Future<SftpClient> opening = client.sftp().then((c) async {
      await c.handshake;
      return c;
    });
    late final Future<SftpClient> result;
    result = opening
        .timeout(_sftpLimit)
        .then<SftpClient>(
          (c) => channel.opened = c,
          onError: (Object e) {
            if (identical(channel.client, result)) channel.client = null;
            // One that opens after all is not used any more.
            if (e is TimeoutException) opening.then((c) => c.close()).ignore();
            final shared = other.client;
            if (e is SSHChannelOpenError && shared != null) return shared;
            throw AppException.from(e, action: 'Starting SFTP');
          },
        );
    return channel.client = result;
  }

  /// Tells that [dead] no longer answers (its operations fail with
  /// [SftpAbortError]): the server ended its SFTP process while the SSH
  /// connection lives on. The next use opens a new channel.
  void forgetSftp(SftpClient dead) {
    for (final channel in [_browsing, _transferring]) {
      if (!identical(channel.opened, dead)) continue;
      channel
        ..client = null
        ..opened = null;
      unawaited(dead.close().catchError((Object _) {}));
    }
  }

  /// Runs a short non-interactive command and returns its stdout.
  Future<String> run(String command) async {
    _ensureOpen();
    final out = await client.run(command, stderr: false);
    return utf8.decode(out, allowMalformed: true);
  }

  void _ensureOpen() {
    if (!isConnected) {
      throw AppException(FailureKind.disconnected, 'The connection to ${target.label} is closed.');
    }
  }

  /// Nothing comes back from the server any more: the connection counts as
  /// lost now, not when the system gives up on it, which can take a quarter
  /// of an hour.
  void _lose() {
    if (!isConnected) return;
    _onClosed(
      AppException(
        FailureKind.disconnected,
        'The server stopped answering.',
        hint: 'It did not answer ${_keepAlive.maxUnanswered} keep-alive messages in a row.',
      ),
    );
    closeClient(client);
  }

  Future<void> close() async {
    if (_closing || !isConnected) return;
    _closing = true;
    _log.event('Disconnecting', {'connectionId': id, 'host': target.host});
    try {
      // Opening and closing SFTP together get two seconds.
      await Future.wait([
        for (final channel in [_browsing, _transferring]) ?channel.client?.then((s) => s.close()),
      ]).timeout(const Duration(seconds: 2));
    } on Object {
      // The connection is going away regardless.
    }
    closeClient(client);
    jumpClients.reversed.forEach(closeClient);
  }

  /// Ends the connection when the app quits: tells the server it is going
  /// (SSH_MSG_DISCONNECT) and closes the socket, without waiting for any
  /// answer. SFTP and the other channels end with the connection.
  Future<void> shutdown() async {
    if (_closing || !isConnected) return;
    _closing = true;
    _log.event('Disconnecting', {'connectionId': id, 'host': target.host});
    // This connection first: it may run through the jump hosts.
    for (final c in [client, ...jumpClients.reversed]) {
      try {
        await c.disconnect();
      } on Object {
        // Going away regardless.
      }
    }
  }

  void _onClosed(Object? error) {
    if (_state == SshConnectionState.disconnected) return;
    _state = SshConnectionState.disconnected;
    _keepAlive.stop();
    jumpClients.reversed.forEach(closeClient);
    final failure = _closing
        ? null
        : error == null
        ? AppException(FailureKind.disconnected, 'The server closed the connection.')
        : AppException.from(error);
    if (failure != null) {
      _log.warn('Connection lost', error: failure.message, context: {'connectionId': id, 'host': target.host});
    }
    _stateController.add(_state);
    if (!_closed.isCompleted) _closed.complete(failure);
    _stateController.close();
    _latencyController.close();
  }
}

class _SftpChannel {
  Future<SftpClient>? client;

  /// The client once it is open.
  SftpClient? opened;
}
