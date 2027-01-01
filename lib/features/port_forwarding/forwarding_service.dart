import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';

import '../../core/errors/app_exception.dart';
import '../../core/logging/app_logger.dart';
import '../../core/security/validators.dart';
import '../../domain/entities/activity_event.dart';
import '../../domain/entities/port_forward_rule.dart';
import '../activity/activity_recorder.dart';
import '../ssh/handshake_reader.dart';
import '../ssh/ssh_connection.dart';
import 'socks_server.dart';
import 'tunnel_pipe.dart';

final _log = Logger('forwarding');

enum ForwardStatus { stopped, starting, active, failed }

class ActiveForward {
  ActiveForward(this.rule);
  final PortForwardRule rule;
  ForwardStatus status = ForwardStatus.starting;
  String? error;
  SshConnection? connection;
  int openConnections = 0;
  int totalConnections = 0;
  int bytesIn = 0;
  int bytesOut = 0;

  /// Actual bound port (differs from the rule when 0 was requested).
  int? boundPort;

  /// Stops listening.
  Future<void> Function()? _stop;

  /// Ends each open connection of this forward.
  final _open = <void Function()>{};
  bool _ended = false;
}

/// Runs port-forwarding rules over SSH connections.
///
/// * Local: a [ServerSocket] here; each accepted socket opens a
///   `direct-tcpip` channel to the target via the server.
/// * Remote: `tcpip-forward` on the server; each incoming channel is
///   connected to the target from this machine.
/// * Dynamic: a SOCKS5 server here ([readSocksRequest]); each CONNECT opens
///   a `direct-tcpip` channel to the destination the client names. (Not
///   dartssh2's own, which never forgets a finished connection and refuses
///   every one after the 128th.)
///
/// Bytes move through [pipeTunnel]. When the SSH connection closes, every
/// forward on it is torn down and marked failed, so no listener outlives its
/// tunnel. One whose connection was lost, not closed by the user, is
/// remembered ([wasLost]) and starts again with the next connection.
class ForwardingService extends ChangeNotifier {
  ForwardingService({this.activity});

  /// Records forwards starting, stopping and failing in the local activity
  /// history.
  final ActivityRecorder? activity;

  /// How long a SOCKS client may take to say where it wants to go.
  @visibleForTesting
  static Duration handshakeTimeout = const Duration(seconds: 10);

  /// How long the server may take to reach a destination.
  static const _dialTimeout = Duration(seconds: 60);

  final _forwards = <String, ActiveForward>{};
  final _lost = <String>{};
  bool _disposed = false;

  void _record(ActiveForward fwd, String action, ActivityOutcome outcome, String summary) {
    if (_disposed) return;
    unawaited(
      activity?.record(
        ActivityCategory.tunnel,
        action,
        outcome: outcome,
        summary: summary,
        connectionId: fwd.rule.connectionId,
        target: fwd.rule.summary,
        details: {'type': fwd.rule.type.name, if (fwd.boundPort != null) 'boundPort': fwd.boundPort},
      ),
    );
  }

  Map<String, ActiveForward> get forwards => Map.unmodifiable(_forwards);
  ActiveForward? statusOf(String ruleId) => _forwards[ruleId];
  int get activeCount => _forwards.values.where((f) => f.status == ForwardStatus.active).length;

  bool isRunning(String ruleId) {
    final s = _forwards[ruleId]?.status;
    return s == ForwardStatus.active || s == ForwardStatus.starting;
  }

  /// Whether the forward was running when its SSH connection was lost, and
  /// has not been stopped or come up again since. A restart that failed (the
  /// server may still hold the port for the lost connection) keeps it, for
  /// the next connection.
  bool wasLost(String ruleId) => _lost.contains(ruleId);

  /// Whether two local listeners on the same port get in each other's way:
  /// the same address, or either one on every address.
  static bool sameListener(PortForwardRule a, PortForwardRule b) {
    if (a.type == ForwardType.remote || b.type == ForwardType.remote || a.bindPort != b.bindPort) return false;
    if (Validators.bindsAllInterfaces(a.bindHost) || Validators.bindsAllInterfaces(b.bindHost)) return true;
    String name(PortForwardRule r) {
      final host = _bareHost(r.bindHost).toLowerCase();
      return host == 'localhost' ? '127.0.0.1' : host;
    }

    return name(a) == name(b);
  }

  /// [host] without the brackets of an IPv6 address.
  static String _bareHost(String host) {
    final h = host.trim();
    return h.startsWith('[') && h.endsWith(']') ? h.substring(1, h.length - 1) : h;
  }

  /// Every address, for `*` as in ssh_config; otherwise as written.
  static Object _bindAddress(String host) {
    final h = _bareHost(host);
    return h == '*' ? InternetAddress.anyIPv4 : h;
  }

  /// Checks whether a local port can be bound right now.
  static Future<bool> isLocalPortFree(String host, int port) async {
    try {
      final s = await ServerSocket.bind(_bindAddress(host), port);
      await s.close();
      return true;
    } on SocketException {
      return false;
    }
  }

  Future<void> start(PortForwardRule rule, SshConnection connection) async {
    final problems = rule.validate();
    if (problems.isNotEmpty) throw AppException(FailureKind.validation, problems.join(' '));
    if (isRunning(rule.id)) return;
    final fwd = ActiveForward(rule);
    final conflict = _forwards.values.where(
      (f) => f.rule.id != rule.id && isRunning(f.rule.id) && sameListener(f.rule, rule),
    );
    if (conflict.isNotEmpty) {
      final failure = AppException(
        FailureKind.portInUse,
        'Port ${rule.bindPort} is already used by forward "${conflict.first.rule.displayName}".',
      );
      // Kept, so a rule that started by itself shows why it did not.
      _forwards[rule.id] = fwd
        ..status = ForwardStatus.failed
        ..error = failure.message;
      notifyListeners();
      throw failure;
    }
    fwd.connection = connection;
    _forwards[rule.id] = fwd;
    connection.retain();
    notifyListeners();
    try {
      if (!connection.isConnected) throw AppException(FailureKind.disconnected, 'The SSH connection is closed.');
      switch (rule.type) {
        case ForwardType.local:
          await _startLocal(fwd, connection.client);
        case ForwardType.remote:
          await _startRemote(fwd, connection.client);
        case ForwardType.dynamic:
          await _startDynamic(fwd, connection.client);
      }
      if (fwd._ended) {
        // Stopped while it was starting: what opened just now closes again.
        await _endListener(fwd);
        return;
      }
      fwd.status = ForwardStatus.active;
      _lost.remove(rule.id);
      _log.event('Forward started', {'type': rule.type.name, 'bind': '${rule.bindHost}:${fwd.boundPort}'});
      _record(fwd, 'forward_started', ActivityOutcome.success, 'Started forward "${rule.displayName}"');
      connection.closed.then((failure) {
        if (fwd._ended || fwd.status != ForwardStatus.active) return;
        final lost = failure != null;
        if (lost) _lost.add(rule.id);
        _record(
          fwd,
          'forward_lost',
          ActivityOutcome.failure,
          'Forward "${rule.displayName}" stopped: the SSH connection ${lost ? 'was lost' : 'closed'}',
        );
        unawaited(
          _teardown(
            fwd,
            error: lost
                ? 'The SSH connection was lost. This starts again when the server is connected again.'
                : 'SSH connection closed',
          ),
        );
      }).ignore();
    } on Object catch (e) {
      // Stopping closes the connection when nothing else uses it: the error
      // that follows is not news.
      if (fwd._ended) return;
      final failure = e is SocketException && _isAddressInUse(e)
          ? AppException(
              FailureKind.portInUse,
              'Port ${rule.bindPort} on ${rule.bindHost} is already in use by another program.',
            )
          : AppException.from(e, action: 'Starting forward');
      _record(
        fwd,
        'forward_failed',
        ActivityOutcome.failure,
        'Could not start forward "${rule.displayName}": ${failure.message}',
      );
      await _teardown(fwd, error: failure.message);
      throw failure;
    } finally {
      notifyListeners();
    }
  }

  static bool _isAddressInUse(SocketException e) {
    final code = e.osError?.errorCode;
    final msg = (e.osError?.message ?? e.message).toLowerCase();
    return code == 98 || code == 48 || code == 10048 || msg.contains('in use');
  }

  /// Listens on the rule's address; [serve] handles each client.
  Future<void> _listen(ActiveForward fwd, Future<void> Function(Socket client) serve) async {
    final rule = fwd.rule;
    final server = await ServerSocket.bind(_bindAddress(rule.bindHost), rule.bindPort);
    fwd.boundPort = server.port;
    final sub = server.listen((client) {
      // A client may be gone before it is read from: that is its business.
      client.done.ignore();
      unawaited(_serve(fwd, client.destroy, () => serve(client)));
    }, onError: (Object e) => _log.warn('A forward could not accept a connection', error: e));
    fwd._stop = () async {
      await sub.cancel();
      await server.close();
    };
  }

  /// Counts one connection while [body] runs. [end] cuts it off when the
  /// forward stops.
  Future<void> _serve(ActiveForward fwd, void Function() end, Future<void> Function() body) async {
    if (fwd._ended) return end();
    fwd._open.add(end);
    fwd.openConnections++;
    fwd.totalConnections++;
    notifyListeners();
    try {
      await body();
    } on Object catch (e) {
      _log.warn('Forward connection failed', error: e, context: {'type': fwd.rule.type.name});
    } finally {
      end();
      fwd._open.remove(end);
      fwd.openConnections--;
      notifyListeners();
    }
  }

  /// Opens a channel to [host]:[port] through the server for [client]. One
  /// that opens after the wait is over, or after the forward stopped, is
  /// closed at once.
  Future<SSHForwardChannel> _dial(ActiveForward fwd, SSHClient ssh, Socket client, String host, int port) async {
    final opening = ssh.forwardLocal(host, port, localHost: client.remoteAddress.address, localPort: client.remotePort);
    final SSHForwardChannel channel;
    try {
      channel = await opening.timeout(_dialTimeout);
    } on TimeoutException {
      opening.then((late) => late.destroy()).ignore();
      rethrow;
    }
    if (fwd._ended) {
      channel.destroy();
      throw AppException(FailureKind.cancelled, 'The forward was stopped.');
    }
    return channel;
  }

  Future<void> _pipe(ActiveForward fwd, Socket socket, Stream<Uint8List> incoming, SSHForwardChannel channel) {
    socket.setOption(SocketOption.tcpNoDelay, true);
    return pipeTunnel(
      socket: socket,
      incoming: incoming,
      channel: channel,
      // Out is towards the server, for every type.
      onSent: (n) {
        fwd.bytesOut += n;
        _progress();
      },
      onReceived: (n) {
        fwd.bytesIn += n;
        _progress();
      },
    );
  }

  final _sinceProgress = Stopwatch()..start();

  /// Shows a running transfer's byte counts, about once a second. The end of
  /// a connection shows the final ones.
  void _progress() {
    if (_sinceProgress.elapsedMilliseconds < 1000) return;
    _sinceProgress.reset();
    notifyListeners();
  }

  Future<void> _startLocal(ActiveForward fwd, SSHClient client) => _listen(fwd, (socket) async {
    final channel = await _dial(fwd, client, socket, fwd.rule.targetHost, fwd.rule.targetPort);
    await _pipe(fwd, socket, socket, channel);
  });

  Future<void> _startDynamic(ActiveForward fwd, SSHClient client) => _listen(fwd, (socket) async {
    final reader = HandshakeReader(socket, peer: 'The SOCKS client', maxBuffered: 1024);
    final SocksDestination to;
    try {
      to = await readSocksRequest(reader, socket).timeout(handshakeTimeout);
    } on SocksRefusal catch (refusal) {
      return _refuse(reader, socket, refusal.reply);
    } on TimeoutException {
      return; // _serve closes it.
    } on AppException {
      return; // It went away: a port check, usually.
    }
    final SSHForwardChannel channel;
    try {
      channel = await _dial(fwd, client, socket, to.host, to.port);
    } on SSHChannelOpenError catch (e) {
      // Not logged: the destinations are the user's browsing.
      return _refuse(reader, socket, SocksReply.forChannelError(e).bytes);
    } on TimeoutException {
      return _refuse(reader, socket, SocksReply.hostUnreachable.bytes);
    } on Object {
      return _refuse(reader, socket, SocksReply.generalFailure.bytes);
    }
    socket.add(SocksReply.succeeded.bytes);
    await _pipe(fwd, socket, reader.handOver().stream, channel);
  });

  /// Tells a SOCKS client why it is turned away, and lets it hang up first
  /// for a moment: closing with input unread would drop the answer.
  Future<void> _refuse(HandshakeReader reader, Socket socket, List<int>? reply) async {
    if (reply == null) return;
    try {
      socket.add(reply);
      await socket.flush();
      await socket.close();
      await reader.handOver().stream.drain<void>().timeout(const Duration(seconds: 2));
    } on Object {
      // It is going away either way.
    }
  }

  Future<void> _startRemote(ActiveForward fwd, SSHClient client) async {
    final rule = fwd.rule;
    final remote = await client.forwardRemote(host: _bareHost(rule.bindHost), port: rule.bindPort);
    if (remote == null) {
      throw AppException(
        FailureKind.portInUse,
        'The server refused to listen on ${rule.bindHost}:${rule.bindPort} (port in use or remote forwarding disabled by AllowTcpForwarding/GatewayPorts).',
      );
    }
    fwd.boundPort = remote.port;
    final sub = remote.connections.listen(
      (channel) => _serve(fwd, channel.destroy, () async {
        final socket = await Socket.connect(rule.targetHost, rule.targetPort, timeout: const Duration(seconds: 10));
        if (fwd._ended) return socket.destroy();
        fwd._open.add(socket.destroy);
        try {
          await _pipe(fwd, socket, socket, channel);
        } finally {
          fwd._open.remove(socket.destroy);
        }
      }),
    );
    fwd._stop = () async {
      await sub.cancel();
      try {
        await client.cancelForwardRemote(remote);
      } on Object {
        // Connection may already be gone.
      }
    };
  }

  /// Stops the forward. A rule that is still starting is stopped as well:
  /// whatever it opens afterwards is closed again.
  Future<void> stop(String ruleId) async {
    _lost.remove(ruleId);
    final fwd = _forwards.remove(ruleId);
    if (fwd == null) return;
    if (fwd.status == ForwardStatus.active) {
      _record(fwd, 'forward_stopped', ActivityOutcome.info, 'Stopped forward "${fwd.rule.displayName}"');
    }
    await _teardown(fwd);
  }

  Future<void> _teardown(ActiveForward fwd, {String? error}) async {
    fwd._ended = true;
    fwd.status = error == null ? ForwardStatus.stopped : ForwardStatus.failed;
    fwd.error = error;
    final conn = fwd.connection;
    fwd.connection = null;
    notifyListeners();
    await _endListener(fwd);
    if (conn != null) await conn.release();
  }

  Future<void> _endListener(ActiveForward fwd) async {
    final stop = fwd._stop;
    fwd._stop = null;
    for (final end in fwd._open.toList()) {
      end();
    }
    try {
      // Bounded: a server that stopped answering never confirms.
      await stop?.call().timeout(const Duration(seconds: 5));
    } on Object catch (e) {
      _log.warn('Error stopping forward', error: e);
    }
  }

  Future<void> stopAll() async {
    await Future.wait(_forwards.keys.toList().map(stop));
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    // First: nothing may be told or recorded any more.
    _disposed = true;
    unawaited(stopAll());
    super.dispose();
  }
}
