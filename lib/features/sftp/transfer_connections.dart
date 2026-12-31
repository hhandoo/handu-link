import 'package:dartssh2/dartssh2.dart';

import '../../core/errors/app_exception.dart';
import '../../domain/entities/entities.dart';
import '../ssh/connection_manager.dart';
import '../ssh/ssh_connection.dart';
import '../ssh/ssh_connector.dart';
import '../ssh/ssh_interaction.dart';
import '../ssh/ssh_target.dart';
import 'transfer_failure.dart';
import 'transfer_task.dart';

/// Where transfers get a new connection when theirs is gone.
abstract interface class TransferConnections {
  /// Tells whenever a connection was opened or ended.
  Stream<void> get changes;

  /// An open connection to [server], or null.
  SshConnection? live(TransferServer server);

  /// Connects to [server] again through its saved record, the usual way:
  /// with its host key checked and the saved login. Throws a
  /// [TransferFailure] saying what is needed, if it cannot.
  ///
  /// Only an [attended] attempt, one the user has just asked for, may show
  /// dialogs. With [accepted], the user has said that a server at another
  /// address or with another key is the right one.
  Future<SshConnection> open(
    TransferServer server, {
    required bool attended,
    bool accepted = false,
    ConnectCancellation? cancellation,
  });

  /// Whether the app may run commands on [server] by itself.
  Future<bool> mayRunCommands(TransferServer server);
}

/// Why a transfer that began on [began] must not go on where its saved record
/// leads [now] without a word of the user; null when it is the same server.
TransferFailure? serverMoved(TransferServer began, TransferServer now) {
  final sameAddress =
      now.host.toLowerCase() == began.host.toLowerCase() && now.port == began.port && now.username == began.username;
  if (!sameAddress) {
    return TransferFailure(
      TransferFailureKind.serverChanged,
      'The saved connection now leads to ${now.address}; this transfer began on ${began.address}.',
    );
  }
  if (began.hostKey == null || now.hostKey == null || began.hostKey == now.hostKey) return null;
  return TransferFailure(
    // Its key is trusted by now, so no dialog about it comes up: whether to
    // go on there is asked instead.
    TransferFailureKind.serverChanged,
    '${began.label} shows another host key than when the transfer began.',
  );
}

/// [TransferConnections] over the app's [ConnectionManager].
class ManagedTransferConnections implements TransferConnections {
  ManagedTransferConnections({
    required this.manager,
    required this.interaction,
    required this.resolve,
    required this.executionPolicy,
  });

  final ConnectionManager manager;

  /// The app's dialogs.
  final SshInteraction Function() interaction;

  /// How the saved record of a server connects now; null when it is gone.
  final Future<SshTarget?> Function(TransferServer server) resolve;

  /// The policy of a saved SSH connection; null when it is gone.
  final Future<ExecutionPolicy?> Function(String connectionId) executionPolicy;

  @override
  Stream<void> get changes => manager.changes;

  @override
  SshConnection? live(TransferServer server) {
    for (final c in manager.active) {
      if (!c.isConnected || c.closedByUser || c.target.agentForwarding != AgentForwarding.off) continue;
      final other = TransferTask.serverOf(c);
      // Behind a jump host or proxy an address says little: another network
      // has the same private ones, and machines made from one image even the
      // same key. There, only the same record counts.
      if ((c.target.jumpChain.isNotEmpty || c.target.proxy != null) && server.key != other.key) continue;
      if (server.isSameServer(other)) return c;
    }
    return null;
  }

  @override
  Future<bool> mayRunCommands(TransferServer server) async {
    final id = server.connectionId;
    if (id == null) return true;
    final policy = await executionPolicy(id);
    return policy != null && policy != ExecutionPolicy.off;
  }

  @override
  Future<SshConnection> open(
    TransferServer server, {
    required bool attended,
    bool accepted = false,
    ConnectCancellation? cancellation,
  }) async {
    if (!server.isSaved) {
      throw TransferFailure(
        TransferFailureKind.notSaved,
        '${server.label} is not a saved connection, so the app cannot connect to it by itself.',
        action: 'Connect to ${server.address} again to continue.',
      );
    }
    final SshTarget? target;
    try {
      target = (await resolve(server))?.withoutSessionOptions();
    } on AppException catch (e) {
      throw TransferFailure(TransferFailureKind.notSaved, e.message, action: e.hint);
    }
    if (target == null) {
      throw TransferFailure(
        TransferFailureKind.notSaved,
        'The saved connection "${server.label}" was deleted.',
        action: 'Connect to ${server.address} again to continue.',
      );
    }
    final leadsTo = TransferServer(
      label: target.label,
      host: target.host,
      port: target.port,
      username: target.username,
    );
    final moved = accepted ? null : serverMoved(server, leadsTo);
    if (moved != null) throw moved;
    final cancel = cancellation ?? ConnectCancellation();
    final unattended = attended ? null : _Unattended(server, cancel);
    final SshConnection connection;
    try {
      connection = await manager.connect(target, unattended ?? interaction(), cancellation: cancel);
    } on Object catch (e) {
      final needed = unattended?.needed;
      if (needed != null) throw needed;
      if (e is AppException && e.kind == FailureKind.cancelled) {
        throw TransferFailure(TransferFailureKind.signInNeeded, 'Signing in to ${server.label} was cancelled.');
      }
      rethrow;
    }
    final other = accepted ? null : serverMoved(server, TransferTask.serverOf(connection));
    if (other != null) {
      await connection.close();
      throw other;
    }
    return connection;
  }
}

/// Answers for a user who is not there: nothing is accepted, and nothing is
/// asked. Remembers what would have been.
class _Unattended implements SshInteraction {
  _Unattended(this.server, this.cancellation);
  final TransferServer server;
  final ConnectCancellation cancellation;

  TransferFailure? needed;

  void _signIn(String what) =>
      needed ??= TransferFailure(TransferFailureKind.signInNeeded, 'Signing in to ${server.label} needs $what.');

  @override
  Future<HostKeyDecision> confirmHostKey(HostKeyPromptRequest request) async {
    needed = TransferFailure(
      TransferFailureKind.hostKey,
      'The host key of ${request.host} is not the one you trusted before.',
    );
    return HostKeyDecision.reject;
  }

  @override
  Future<SecretAnswer?> requestPassword(PromptTarget target, {bool retry = false}) async {
    _signIn('your password');
    return null;
  }

  @override
  Future<SecretAnswer?> requestPassphrase(String keyLabel, {bool retry = false}) async {
    _signIn('the passphrase of a key');
    return null;
  }

  @override
  Future<List<String>?> keyboardInteractive(PromptTarget target, SSHUserInfoRequest request) async {
    _signIn('an answer from you');
    return null;
  }

  @override
  Future<AgentUseDecision> confirmAgentUse(AgentUseRequest request) async => AgentUseDecision.deny;

  @override
  void Function() securityKeyPresence(SecurityKeyRequest request) {
    // Nobody may be there to touch it, and it would wait for long.
    _signIn('a touch of your security key');
    cancellation.cancel();
    return () {};
  }
}
