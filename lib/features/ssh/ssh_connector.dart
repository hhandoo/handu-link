import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:logging/logging.dart';
import 'package:uuid/uuid.dart';

import '../../app/configuration/app_identity.dart';
import '../../core/platform/platform_info.dart';
import '../../core/errors/app_exception.dart';
import '../../core/logging/app_logger.dart';
import '../../core/security/redaction.dart';
import '../../core/security/validators.dart';
import '../../domain/entities/activity_event.dart';
import '../../domain/entities/connection_settings.dart';
import '../../domain/entities/connection_profile.dart';
import '../../domain/entities/session_history.dart';
import '../../domain/entities/ssh_key.dart';
import '../../domain/interfaces/repositories.dart';
import '../../domain/services/known_hosts.dart';
import '../../domain/services/ssh_certificate.dart';
import '../../domain/services/ssh_key_codec.dart';
import '../activity/activity_recorder.dart';
import '../credentials/credential_vault.dart';
import 'auth_prompts.dart';
import 'forwarded_agent_handler.dart';
import 'host_key_verifier.dart';
import 'keep_alive.dart';
import 'proxy_connector.dart';
import 'saved_password_linker.dart';
import 'session_setup_notice.dart';
import 'ssh_agent_client.dart';
import 'ssh_connection.dart';
import 'ssh_interaction.dart';
import 'ssh_target.dart';

final _log = Logger('ssh.connector');

typedef SocketFactory = Future<SSHSocket> Function(String host, int port, Duration timeout);

/// Lets the caller abort a connection attempt (e.g. closing the tab).
class ConnectCancellation {
  ConnectCancellation({this.onStage});

  /// Hears how far the attempt is.
  final void Function(SshConnectStage stage)? onStage;

  bool _cancelled = false;
  bool _finished = false;
  final _listeners = <void Function()>[];
  bool get isCancelled => _cancelled;

  /// Disarms the token once connecting has finished. Without this a later
  /// [cancel] (closing a tab) would force-close a connection that other
  /// tabs, SFTP or forwards share.
  void _finish() {
    _finished = true;
    _listeners.clear();
  }

  void cancel() {
    if (_cancelled || _finished) return;
    _cancelled = true;
    for (final l in List.of(_listeners)) {
      l();
    }
  }

  /// Calls [l] on [cancel], or right away when that came already.
  void onCancel(void Function() l) => _cancelled ? l() : _listeners.add(l);
}

/// Progress messages for the UI ("Connecting to bastion…").
typedef ConnectProgress = void Function(String message);

/// How far a connection attempt is, for showing more than "connecting".
enum SshConnectStage {
  /// Reaching the server and checking its host key.
  connecting,

  /// The host key is trusted; signing in.
  authenticating,
}

/// Establishes authenticated SSH connections.
///
/// Responsibilities: TCP connect with timeout, host-key verification via
/// [HostKeyVerifier], building authentication from stored credentials,
/// prompting through [SshInteraction] when something is missing or wrong,
/// tunnelling through jump hosts, and recording session history.
class SshConnector {
  SshConnector({
    required this.vault,
    required this.verifier,
    required this.history,
    required this.keys,
    this.activity,
    SshAgentClient? agent,
    SocketFactory? socketFactory,
    ProxyConnector? proxyConnector,
    this.passwordLinker,
  }) : _agent = agent ?? SshAgentClient(),
       _socketFactory = socketFactory ?? ((h, p, t) => SSHSocket.connect(h, p, timeout: t)),
       _proxyConnector = proxyConnector ?? const UnavailableProxyConnector();

  final CredentialVault vault;
  final HostKeyVerifier verifier;
  final SessionHistoryRepository history;
  final SshKeyRepository keys;

  /// Records connection attempts in the local activity history.
  final ActivityRecorder? activity;
  final SshAgentClient _agent;
  final SocketFactory _socketFactory;

  /// Opens the first hop's TCP connection when it goes through a proxy.
  final ProxyConnector _proxyConnector;

  /// Gives a server that has no saved password the one saved from its
  /// prompt. Without it, only an existing saved password can be changed.
  final SavedPasswordLinker? passwordLinker;
  static const _uuid = Uuid();
  static const _maxPasswordAttempts = 3;

  Future<SshConnection> connect(
    SshTarget target,
    SshInteraction interaction, {
    ConnectCancellation? cancellation,
    ConnectProgress? onProgress,
  }) async {
    final started = DateTime.now();
    final sw = Stopwatch()..start();
    final ui = _GuardedInteraction(interaction, _PromptGuard(sw.stop, sw.start), cancellation);
    final jumpClients = <SSHClient>[];
    final historyId = _uuid.v4();
    final session = _SessionSetup(cancellation?.onStage);
    final notices = session.notices;
    try {
      for (final hop in target.jumpChain) {
        onProgress?.call('Connecting to jump host ${hop.label}…');
        final hopClient = await _openAuthenticated(hop, ui, cancellation, previous: jumpClients.lastOrNull);
        jumpClients.add(hopClient);
      }
      onProgress?.call('Connecting to ${target.label}…');
      cancellation?.onStage?.call(SshConnectStage.connecting);
      final client = await _openAuthenticated(
        target,
        ui,
        cancellation,
        previous: jumpClients.lastOrNull,
        session: session,
      );
      client.done.whenComplete(notices.close).ignore();
      if (cancellation?.isCancelled == true) {
        closeClient(client);
        throw AppException(FailureKind.cancelled, 'Connection cancelled.');
      }
      sw.stop();
      cancellation?._finish();
      if (target.profileId != null) {
        await _record(
          SessionHistoryEntry(
            id: historyId,
            connectionId: target.profileId,
            host: target.host,
            port: target.port,
            username: target.username,
            startedAt: started,
            outcome: SessionOutcome.connected,
            latencyMs: sw.elapsedMilliseconds,
          ),
        );
      }
      _log.event('Connected', {
        'host': target.host,
        'port': target.port,
        'hops': target.jumpChain.length,
        'ms': sw.elapsedMilliseconds,
        if (target.firstHopProxy != null) 'proxy': target.firstHopProxy!.type.name,
        if (target.agentForwarding != AgentForwarding.off) 'agentForwarding': target.agentForwarding.name,
        if (target.envVars.isNotEmpty) 'envVars': target.envVars.length,
      });
      await activity?.record(
        ActivityCategory.connection,
        'connect',
        outcome: ActivityOutcome.success,
        summary: 'Connected to ${target.label}',
        connectionId: target.profileId,
        target: _address(target),
        duration: sw.elapsed,
        details: {
          if (target.jumpChain.isNotEmpty) 'jumpHosts': target.jumpChain.length,
          if (target.firstHopProxy != null) 'proxy': target.firstHopProxy!.name,
          if (target.agentForwarding != AgentForwarding.off) 'agentForwarding': target.agentForwarding.name,
        },
      );
      return SshConnection(
        id: _uuid.v4(),
        target: target,
        client: client,
        jumpClients: jumpClients,
        handshakeLatency: sw.elapsed,
        historyId: target.profileId == null ? null : historyId,
        hostKeyFingerprint: session.hostKey,
        notices: notices.stream,
        setupNotices: session.early.toList(),
        environment: target.envVars.isEmpty ? null : () => environmentFor(target),
      );
    } on Object catch (e, st) {
      unawaited(notices.close());
      jumpClients.reversed.forEach(closeClient);
      final failure = cancellation?.isCancelled == true
          ? AppException(FailureKind.cancelled, 'Connection cancelled.')
          : AppException.from(e, action: 'Connecting to ${target.label}');
      if (failure.kind != FailureKind.cancelled) {
        _log.warn(
          'Connection failed',
          error: failure.message,
          context: {'host': target.host, 'port': target.port, 'kind': failure.kind.name},
        );
        if (failure.kind == FailureKind.unknown) _log.failure('Unexpected connection error', error: e, stackTrace: st);
      }
      if (failure.kind != FailureKind.cancelled) {
        final auth = failure.kind == FailureKind.authentication;
        await activity?.record(
          auth ? ActivityCategory.authentication : ActivityCategory.connection,
          auth ? 'authentication_failed' : 'connect_failed',
          outcome: ActivityOutcome.failure,
          summary: '${auth ? 'Authentication failed for' : 'Could not connect to'} ${target.label}: ${failure.message}',
          connectionId: target.profileId,
          target: _address(target),
          details: {'kind': failure.kind.name},
        );
      }
      if (target.profileId != null && failure.kind != FailureKind.cancelled) {
        await _record(
          SessionHistoryEntry(
            id: historyId,
            connectionId: target.profileId,
            host: target.host,
            port: target.port,
            username: target.username,
            startedAt: started,
            endedAt: DateTime.now(),
            outcome: SessionOutcome.failed,
            errorMessage: failure.message,
          ),
        );
      }
      throw failure;
    }
  }

  /// The values of [target]'s environment variables, secret ones read from
  /// the credential store now. A secret whose value is missing is left out.
  Future<Map<String, String>> environmentFor(SshTarget target) async {
    final out = <String, String>{};
    for (final v in target.envVars) {
      final scope = v.scope;
      if (scope != null) {
        out.addAll(await vault.envValues(scope, [v.variable]));
      } else if (!v.variable.secret) {
        out[v.name] = v.variable.value;
      }
    }
    return out;
  }

  static String _address(SshTarget t) => '${t.username}@${t.host}${t.port == 22 ? '' : ':${t.port}'}';

  /// History is best effort: a failed write (for example because the profile
  /// was deleted meanwhile) must neither leak a live connection nor replace
  /// the real connection error.
  Future<void> _record(SessionHistoryEntry entry) async {
    try {
      await history.add(entry);
    } on Object catch (e) {
      _log.warn('Could not record session history', error: e);
    }
  }

  /// Opens one hop, retrying password prompts on authentication failure.
  ///
  /// [session] is given for the final target only: it alone gets agent
  /// forwarding and environment variables, and reports what the server
  /// refused of them.
  Future<SSHClient> _openAuthenticated(
    SshTarget target,
    SshInteraction interaction,
    ConnectCancellation? cancellation, {
    SSHClient? previous,
    _SessionSetup? session,
  }) async {
    var ciphers = cipherPreference();
    var attempt = 0;
    var auth = _AuthState();
    while (true) {
      attempt++;
      try {
        return await _openOnce(target, interaction, cancellation, auth, previous, ciphers, session);
      } on _NoCommonMac {
        // The server takes AES-CTR only with MACs this client lacks. AES-GCM
        // needs no MAC, so ask again in the library's own order, GCM first.
        _log.event('Retrying with AES-GCM first', {'host': target.host});
        ciphers = null;
        attempt--;
        continue;
      } on AppException catch (e) {
        // A password the server took, when the step after it failed, is good.
        final passwordWasTried = auth.passwordOffered && !auth.passwordAccepted;
        final rejected = e.kind == FailureKind.authentication;
        if (passwordWasTried && (rejected || e.kind == FailureKind.cancelled)) {
          // A password that did not get through is never sent again unasked,
          // not even after the last attempt or a cancel.
          await vault.clearSessionPassword(target.cacheKey);
        }
        final typed = passwordWasTried || auth.promptAnswered;
        if (rejected &&
            typed &&
            !auth.promptCancelled &&
            attempt < _maxPasswordAttempts &&
            cancellation?.isCancelled != true) {
          _log.event('Login rejected; prompting again', {'host': target.host, 'attempt': attempt});
          auth = auth.next(passwordRejected: passwordWasTried);
          continue;
        }
        rethrow;
      }
    }
  }

  Future<SSHClient> _openOnce(
    SshTarget target,
    SshInteraction interaction,
    ConnectCancellation? cancellation,
    _AuthState auth,
    SSHClient? previous,
    List<SSHCipherType>? ciphers,
    _SessionSetup? session,
  ) async {
    if (cancellation?.isCancelled == true) throw AppException(FailureKind.cancelled, 'Connection cancelled.');
    final watchdog = _Watchdog(target.connectTimeout);
    final prompting = _PromptGuard(watchdog.pause, watchdog.resume);
    final guardedUi = _GuardedInteraction(interaction, prompting);

    final socket = CountingSocket(await _openSocket(target, previous, cancellation));
    final List<SSHIdentity> identities;
    final Set<String> trustedTypes;
    try {
      identities = await _identities(target, guardedUi, auth);
      trustedTypes = await verifier.trustedKeyTypes(target.host, target.port);
    } on Object {
      // No client owns the socket yet: it would stay open.
      socket.destroy();
      rethrow;
    }

    HostKeyRejection? rejection;
    var hostKeySeen = false;
    // Agent forwarding and environment variables belong to the final
    // target. Requests go out pipelined then, so a refused one leaves the
    // shell open and is reported (through printDebug) instead of failing.
    final forwarding = session != null && target.agentForwarding != AgentForwarding.off;
    final agentHandler = forwarding && _agent.isConfigured
        ? ForwardedAgentHandler(
            agent: _agent,
            mode: target.agentForwarding,
            interaction: guardedUi,
            server: target.label,
            onSignature: (fingerprint, {required allowed}) => unawaited(
              activity?.record(
                ActivityCategory.security,
                allowed ? 'agent_forwarded_signature' : 'agent_forwarded_signature_denied',
                outcome: allowed ? ActivityOutcome.success : ActivityOutcome.cancelled,
                summary: allowed
                    ? '${target.label} used a forwarded agent key'
                    : 'Refused ${target.label} the use of a forwarded agent key',
                connectionId: target.profileId,
                target: _address(target),
                details: {'key': fingerprint},
              ),
            ),
          )
        : null;
    if (forwarding && agentHandler == null) {
      session.early.add(const SessionSetupNotice(SessionNoticeKind.agentUnavailable));
    }
    final sessionOptions = session != null && (agentHandler != null || target.envVars.isNotEmpty);

    // For a saved key the server decides whether that is enough: a second
    // step is answered once it took the key, never instead of it.
    bool secondStepOnly() => !_usesKeyboardInteractive(target) && auth.accepted.isEmpty;

    final client = _AuthClient(
      socket,
      username: target.username,
      ident: AppIdentity.sshIdent,
      algorithms: SSHAlgorithms(hostkey: hostKeyPreference(trustedTypes), cipher: ciphers),
      // The final connection has its own [KeepAlive], which also notices a
      // server that stopped answering.
      keepAliveInterval: session != null || target.keepAlive == Duration.zero ? null : target.keepAlive,
      identities: identities,
      agentHandler: agentHandler,
      pipelineChannelRequests: sessionOptions,
      printDebug: (message) {
        auth.onDebug(message);
        if (sessionOptions) _onDebug(message, session.notices);
      },
      onVerifyHostKey: (type, fingerprintBytes) async {
        hostKeySeen = true;
        final fingerprint = utf8.decode(fingerprintBytes);
        // Connections meeting the same new key at once ask once: the others
        // then find it trusted (or still unknown, if it was rejected).
        final (ok, why) = await _oneAtATime(
          'host:${target.host.toLowerCase()}:${target.port}',
          guardedUi,
          () => verifier.verify(
            host: target.host,
            port: target.port,
            algorithm: type,
            fingerprint: fingerprint,
            interaction: guardedUi,
          ),
        );
        rejection = why;
        if (ok) session?.hostKeyAccepted(fingerprint);
        return ok;
      },
      onPasswordRequest: () async {
        final offered = _usesPassword(target) || (!_usesKeyboardInteractive(target) && auth.accepted.isNotEmpty);
        return offered ? _password(target, guardedUi, auth) : null;
      },
      onAuthTrace: auth.onTrace,
      tracing: () => auth.started && !auth.done,
      noMorePrompts: () => auth.started && identities.isNotEmpty && secondStepOnly(),
      onUserInfoRequest: (req) async => secondStepOnly() ? null : _keyboardInteractive(target, guardedUi, auth, req),
      onUserauthBanner: (banner) =>
          _log.event('Server banner received', {'host': target.host, 'length': banner.length}),
    );

    cancellation?.onCancel(() => closeClient(client));
    watchdog.start(() => closeClient(client));
    try {
      await client.authenticated;
      auth.done = true;
      watchdog.stop();
      if (auth.passwordOffered && auth.passwordToRemember != null) {
        await _rememberPassword(target, auth.passwordToRemember!, guardedUi);
      }
      await _markUsed(target, auth);
      return client;
    } on Object catch (e) {
      watchdog.stop();
      closeClient(client);
      if (cancellation?.isCancelled == true) throw AppException(FailureKind.cancelled, 'Connection cancelled.');
      if (watchdog.fired) {
        throw AppException(
          FailureKind.timeout,
          'Timed out while negotiating with ${target.host}.',
          hint: 'The server accepted the TCP connection but did not complete the SSH handshake in time.',
        );
      }
      // Nothing was exchanged yet: no key was seen and nothing was asked.
      if (ciphers != null && !hostKeySeen && _noCommonMac(e)) throw const _NoCommonMac();
      if (rejection != null) {
        throw AppException(
          rejection!.status == HostKeyStatus.changed ? FailureKind.hostKeyChanged : FailureKind.hostKeyRejected,
          rejection!.message,
        );
      }
      if (auth.keyError != null) throw auth.keyError!;
      // Nothing was sent because the saved password could not be read, and
      // the user did not type one: the server rejected nothing.
      if (auth.storeError != null && !auth.passwordOffered && !auth.promptAnswered) throw auth.storeError!;
      // Closing the dialog is no failed login: the server has refused nothing.
      if (auth.promptCancelled && !auth.isRetry && !auth.passwordOffered && !auth.promptAnswered) {
        throw AppException(FailureKind.cancelled, 'Signing in to ${target.label} was cancelled.');
      }
      // dartssh2 reports any early close as an "auth abort". Without a host
      // key exchange no credential was ever offered, so blaming the username
      // or password would be wrong.
      if (e is SSHAuthAbortError && !hostKeySeen) {
        throw AppException(
          FailureKind.network,
          '${target.host} closed the connection before the SSH handshake completed.',
          cause: e,
          hint:
              'The server may be blocking this address temporarily after failed logins (fail2ban, PerSourcePenalties), '
              'be overloaded, or not be an SSH server.',
        );
      }
      throw AppException.from(e, action: 'Connecting to ${target.label}');
    }
  }

  /// Opens the way to [target]'s port: through the [previous] hop, its proxy,
  /// or directly. Cancelling stops the wait at once.
  Future<SSHSocket> _openSocket(SshTarget target, SSHClient? previous, ConnectCancellation? cancellation) async {
    final proxy = previous == null ? target.proxy : null;
    final timeout = target.connectTimeout;
    try {
      if (previous != null) {
        return await _abortable(previous.forwardLocal(target.host, target.port), timeout, cancellation);
      }
      if (proxy != null) {
        final password = proxy.credentialId == null ? null : await vault.readPassword(proxy.credentialId!);
        final opening = _proxyConnector.connect(
          proxy: proxy,
          host: target.host,
          port: target.port,
          timeout: timeout,
          password: password,
        );
        return await _abortable(opening, null, cancellation);
      }
      return await _abortable(_socketFactory(target.host, target.port, timeout), null, cancellation);
    } on SSHChannelOpenError catch (e) {
      throw AppException(
        FailureKind.network,
        'The jump host could not reach ${target.host}:${target.port} (${e.description}).',
      );
    } on Object catch (e) {
      if (e is! TimeoutException && !(e is SocketException && _timedOut(e))) rethrow;
      throw AppException(
        FailureKind.timeout,
        proxy == null
            ? 'Timed out connecting to ${target.host}:${target.port}.'
            : 'Timed out connecting to ${target.host}:${target.port} through the proxy ${proxy.name}.',
        hint: 'Check the address and port, firewalls, and your network.',
      );
    }
  }

  static bool _timedOut(SocketException e) => '${e.message} ${e.osError?.message}'.toLowerCase().contains('timed out');

  /// [opening], unless the wait passes [timeout] or the user cancels first.
  /// A socket that opens after that is closed at once.
  static Future<SSHSocket> _abortable(Future<SSHSocket> opening, Duration? timeout, ConnectCancellation? cancellation) {
    final result = Completer<SSHSocket>();
    void fail(Object error) {
      if (!result.isCompleted) result.completeError(error);
    }

    final timer = timeout == null ? null : Timer(timeout, () => fail(TimeoutException('connect', timeout)));
    opening
        .then((socket) {
          if (result.isCompleted) return socket.destroy();
          result.complete(socket);
        }, onError: fail)
        .whenComplete(() => timer?.cancel())
        .ignore();
    cancellation?.onCancel(() => fail(AppException(FailureKind.cancelled, 'Connection cancelled.')));
    return result.future;
  }

  /// Turns the library's report of a refused session request into a notice.
  /// Nothing else from its debug output is kept, and variable names are not
  /// logged.
  static void _onDebug(String? message, StreamController<SessionSetupNotice> notices) {
    if (message == null) return;
    final notice = SessionSetupNotice.parse(message);
    if (notice == null) return;
    _log.event('Session option refused', {'kind': notice.kind.name});
    if (!notices.isClosed) notices.add(notice);
  }

  /// Host key algorithms to offer, known types first, like OpenSSH's
  /// `order_hostkeyalgs`: a server that has a trusted key presents it, so a
  /// key of another type stands out instead of being routine.
  static List<SSHHostkeyType> hostKeyPreference(Set<String> trustedTypes) {
    const all = SSHAlgorithms();
    bool known(SSHHostkeyType t) => trustedTypes.contains(KnownHostsMatcher.normalizeKeyType(t.name));
    return [...all.hostkey.where(known), ...all.hostkey.where((t) => !known(t))];
  }

  /// The ciphers to offer, fastest first for this device.
  ///
  /// On Windows the library's default stands: AES-GCM runs on the system's
  /// own crypto there and leads. Elsewhere every cipher runs in Dart, where
  /// AES-GCM moves 1-2 MB/s against about 10 MB/s for AES-CTR with an
  /// encrypt-then-MAC HMAC, so a server without ChaCha20-Poly1305 gets CTR
  /// rather than a transfer that crawls and keeps the window busy. Every one
  /// of these is in OpenSSH's default set; none is weaker than the others.
  static List<SSHCipherType>? cipherPreference({bool? windows}) => (windows ?? PlatformInfo.isWindows)
      ? null
      : const [
          SSHCipherType.chacha20poly1305,
          SSHCipherType.aes256ctr,
          SSHCipherType.aes128ctr,
          SSHCipherType.aes256gcm,
          SSHCipherType.aes128gcm,
        ];

  /// The server and this client agreed on a cipher that needs a MAC, but on
  /// no MAC: dartssh2 stops before the key exchange.
  static bool _noCommonMac(Object e) {
    final reason = e is SSHAuthAbortError ? e.reason : null;
    final inner = reason is SSHInternalError ? reason.error : null;
    return inner is StateError && inner.message.contains('MAC algorithm');
  }

  /// For each secret, the turn of the last connection waiting for it.
  final _turns = <String, Future<void>>{};

  /// Runs [body] for one connection at a time among those that need the same
  /// [secret], so a later one finds the earlier one's answer instead of asking
  /// again. Waiting for a turn, like answering, does not count against the
  /// connect timeout.
  Future<T> _oneAtATime<T>(String secret, SshInteraction ui, Future<T> Function() body) async {
    final previous = _turns[secret];
    final done = Completer<void>();
    final mine = done.future;
    _turns[secret] = mine;
    try {
      if (previous != null && ui is _GuardedInteraction) {
        await ui.guard.run(() => previous);
      } else if (previous != null) {
        await previous;
      }
      return await body();
    } finally {
      done.complete();
      // The last in line leaves nothing behind.
      _turns.removeWhere((key, turn) => key == secret && identical(turn, mine));
    }
  }

  bool _usesPassword(SshTarget t) => t.authMethod == AuthMethod.password || t.tryAgentAndPassword;

  bool _usesKeyboardInteractive(SshTarget t) =>
      t.authMethod == AuthMethod.password || t.authMethod == AuthMethod.keyboardInteractive || t.tryAgentAndPassword;

  Future<List<SSHIdentity>> _identities(SshTarget target, SshInteraction ui, _AuthState auth) async {
    final result = <SSHIdentity>[];
    if (target.authMethod == AuthMethod.publicKey) {
      if (target.keyId == null) {
        throw AppException(FailureKind.validation, 'No SSH key is selected for ${target.label}.');
      }
      final key = await keys.getById(target.keyId!);
      if (key == null) throw AppException(FailureKind.notFound, 'The selected SSH key no longer exists.');
      if (key.source == SshKeySource.securityKey) {
        result.addAll(await _securityKeyIdentities(target, key, ui, auth));
      } else {
        result.addAll(await _keyIdentities(target, key, ui, auth));
      }
    }
    if (target.authMethod == AuthMethod.agent || target.tryAgentAndPassword) {
      if (_agent.isConfigured) {
        try {
          result.addAll(
            await _agent.identities(
              fingerprint: target.agentKeyFingerprint,
              aroundSign: (key, sign) => _agentSign(target, ui, auth, key, sign),
            ),
          );
        } on AppException catch (e) {
          if (target.authMethod == AuthMethod.agent) rethrow;
          _log.event('SSH agent unavailable for jump hop', {'reason': e.message});
        }
      } else if (target.authMethod == AuthMethod.agent) {
        throw AppException(
          FailureKind.authentication,
          'No SSH agent is available.',
          hint: PlatformInfo.hasSshAgent
              ? 'Start ssh-agent (or the OpenSSH Authentication Agent service on Windows) and add a key with ssh-add.'
              : 'Android has no SSH agent. Edit the connection and choose a password or a saved key.',
        );
      }
    }
    return result;
  }

  /// An agent signature can wait for the user (a security-key touch, an
  /// `ssh-add -c` confirmation): that time does not count against the
  /// connect timeout, and a security key shows "Touch your security key".
  Future<SSHSignature> _agentSign(
    SshTarget target,
    SshInteraction ui,
    _AuthState auth,
    SshAgentKey key,
    Future<SSHSignature> Function() sign,
  ) async {
    if (!key.isSecurityKey) return _paused(ui, sign);
    final dismiss = ui.securityKeyPresence(
      SecurityKeyRequest(server: target.label, keyComment: key.comment, fingerprint: key.fingerprint),
    );
    try {
      return await _paused(ui, sign).timeout(
        securityKeyTimeout,
        onTimeout: () => throw AppException(
          FailureKind.authentication,
          'The security key was not touched in time.',
          hint: 'Touch the key when its light blinks, then connect again.',
        ),
      );
    } on AppException catch (e) {
      final error = e.message.contains('in time')
          ? e
          : AppException(
              FailureKind.authentication,
              'The security key did not sign: it was not touched, or it needs a PIN the agent could not ask for.',
              hint:
                  'Touch the key when its light blinks. A key that needs a PIN must be added with ssh-add from a '
                  'terminal, and the agent needs an askpass program to ask for the PIN.',
            );
      auth.keyError ??= error;
      throw error;
    } finally {
      dismiss();
    }
  }

  /// How long a security key may wait for its touch.
  static const securityKeyTimeout = Duration(seconds: 60);

  /// A FIDO2 security key saved as a public-only reference: the agent holds
  /// the key handle and signs, and only this key (with its certificates) is
  /// offered.
  Future<List<SSHIdentity>> _securityKeyIdentities(
    SshTarget target,
    SshKeyMetadata key,
    SshInteraction ui,
    _AuthState auth,
  ) async {
    if (!_agent.isConfigured) {
      throw AppException(
        FailureKind.authentication,
        'The security key "${key.label}" is used through the SSH agent, and no agent is available.',
        hint: PlatformInfo.hasSshAgent
            ? 'Start ssh-agent (on Windows, the OpenSSH Authentication Agent service), plug the key in and add it '
                  'with ssh-add.'
            : 'Security keys need an SSH agent, which this device does not have.',
      );
    }
    try {
      final found = await _agent.identities(
        fingerprint: key.fingerprint,
        aroundSign: (agentKey, sign) => _agentSign(target, ui, auth, agentKey, sign),
      );
      auth.usedKeyId = key.id;
      return found;
    } on AppException catch (e) {
      if (!e.message.contains('does not hold')) rethrow;
      throw AppException(
        FailureKind.authentication,
        'The security key "${key.label}" is not loaded in the SSH agent.',
        hint: 'Plug the key in and add it with ssh-add (ssh-add -K loads a resident key from the device).',
      );
    }
  }

  /// Runs [body] with every clock behind [ui] stopped.
  static Future<T> _paused<T>(SshInteraction ui, Future<T> Function() body) =>
      ui is _GuardedInteraction ? ui.guard.run(() => _paused(ui._inner, body)) : body();

  /// Builds an identity from the stored public key. The private key is
  /// read and decrypted only when the server has accepted the public key
  /// (probe) and asks for a signature, i.e. after host-key verification.
  ///
  /// A certificate attached to the key (stored, or read from its file now)
  /// is offered first, with the same signer, so the passphrase is asked
  /// once whichever the server takes.
  Future<List<SSHIdentity>> _keyIdentities(
    SshTarget target,
    SshKeyMetadata key,
    SshInteraction ui,
    _AuthState auth,
  ) async {
    final keyId = key.id;
    final parts = key.publicKey.trim().split(RegExp(r'\s+'));
    if (parts.length < 2) {
      throw AppException(FailureKind.keyDecode, 'The stored public key for "${key.label}" is malformed.');
    }
    final blob = base64.decode(parts[1]);
    auth.usedKeyId = keyId;
    List<SSHKeyPair>? decoded;
    Future<SSHSignature> signer(Uint8List data) async {
      try {
        decoded ??= await _keyPairs(keyId, ui);
        return decoded!.first.sign(data);
      } on AppException catch (e) {
        auth.keyError = e;
        rethrow;
      }
    }

    final plain = SSHIdentity.custom(
      type: key.algorithm == 'ssh-rsa' ? 'rsa-sha2-256' : key.algorithm,
      publicKey: SSHRawHostKey(blob),
      comment: key.label,
      shouldProbe: true,
      signer: signer,
    );
    final cert = await _storedCertificate(target, key, blob);
    if (cert == null) return [plain];
    return [
      SSHIdentity.custom(
        type: cert.loginAlgorithm(),
        publicKey: SSHRawHostKey(cert.blob),
        comment: key.label,
        shouldProbe: true,
        signer: signer,
      ),
      plain,
    ];
  }

  /// The certificate to offer with [key], or null. A path is read again at
  /// every connection (short-lived certificates are renewed outside the
  /// app). One that cannot be read, does not belong to the key, or is not
  /// valid now is skipped with a warning in the activity log, and the plain
  /// key is still offered. The key id inside (often an e-mail address) is
  /// never logged: the serial and the CA fingerprint are.
  Future<SshCertificate?> _storedCertificate(SshTarget target, SshKeyMetadata key, Uint8List keyBlob) async {
    Future<Null> skip(String reason, {SshCertificate? cert}) async {
      _log.event('Certificate skipped', {'key': key.fingerprint, 'reason': reason});
      await activity?.record(
        ActivityCategory.authentication,
        'certificate_skipped',
        outcome: ActivityOutcome.info,
        summary: 'Did not offer the certificate of "${key.label}" to ${target.label}: $reason',
        connectionId: target.profileId,
        target: _address(target),
        details: {
          'key': key.fingerprint,
          'reason': reason,
          if (cert != null) 'serial': cert.serial,
          if (cert != null) 'ca': cert.caFingerprint,
        },
      );
      return null;
    }

    String? text = key.certificate;
    final path = key.certificatePath;
    if (path != null && path.isNotEmpty) {
      if (Validators.certificatePath(path, windows: PlatformInfo.isWindows) != null) {
        return skip('its certificate path is not a local file');
      }
      try {
        final file = File(path);
        if (await file.length() > SshCertificate.maxBytes * 2) return await skip('its certificate file is too large');
        text = await file.readAsString();
      } on FileSystemException {
        return await skip('its certificate file could not be read');
      }
    }
    if (text == null || text.trim().isEmpty) return null;
    final SshCertificate cert;
    try {
      cert = SshCertificate.parse(text);
    } on FormatException {
      return skip('its certificate could not be read');
    }
    if (base64.encode(cert.publicKeyBlob) != base64.encode(keyBlob)) {
      return skip('the certificate is for another key', cert: cert);
    }
    final now = DateTime.now();
    if (cert.isExpiredAt(now)) return skip('the certificate has expired', cert: cert);
    if (cert.isNotYetValidAt(now)) return skip('the certificate is not valid yet', cert: cert);
    return cert;
  }

  Future<List<SSHKeyPair>> _keyPairs(String keyId, SshInteraction ui) async {
    final key = await keys.getById(keyId);
    if (key == null) throw AppException(FailureKind.notFound, 'The selected SSH key no longer exists.');
    final pem = await vault.readPrivateKey(keyId);
    if (pem == null) {
      throw AppException(
        FailureKind.notFound,
        'The private key for "${key.label}" is missing from the credential store.',
        hint: 'Re-import the key in SSH Keys.',
      );
    }
    if (!key.encrypted) return SshKeyCodec.decode(pem);
    // Several connections may need this key at once (restoring the
    // workspace): one asks for the passphrase, the others use its answer.
    return _oneAtATime('key:$keyId', ui, () => _unlock(keyId, key, pem, ui));
  }

  Future<List<SSHKeyPair>> _unlock(String keyId, SshKeyMetadata stale, String pem, SshInteraction ui) async {
    SshKeyMetadata? key = await keys.getById(keyId) ?? stale;
    AppException? storeError;
    String? passphrase;
    try {
      passphrase = await vault.readSavedPassphrase(key);
    } on AppException catch (e) {
      _log.warn('Could not read the saved passphrase', error: redact(e.message));
      storeError = e;
    }
    var retry = false;
    for (var i = 0; i < 4; i++) {
      if (passphrase == null) {
        final answer = await ui.requestPassphrase(key!.label, retry: retry);
        if (answer == null) {
          throw storeError ?? AppException(FailureKind.cancelled, 'Passphrase entry was cancelled.');
        }
        try {
          final pairs = await _decode(pem, answer.value);
          await _rememberPassphrase(key, answer, ui);
          return pairs;
        } on AppException catch (e) {
          if (e.kind != FailureKind.keyPassphrase) rethrow;
          retry = true;
          continue;
        }
      }
      try {
        return await _decode(pem, passphrase);
      } on AppException catch (e) {
        if (e.kind != FailureKind.keyPassphrase) rethrow;
        // A remembered passphrase no longer works: forget it and ask.
        key = await vault.forgetPassphrase(key!);
        passphrase = null;
        retry = true;
      }
    }
    throw AppException(FailureKind.keyPassphrase, 'The private key passphrase is incorrect.');
  }

  /// A passphrase that cannot be saved still unlocked the key.
  Future<void> _rememberPassphrase(SshKeyMetadata key, SecretAnswer answer, SshInteraction ui) async {
    try {
      await vault.storePassphrase(key, answer.value, persist: answer.remember);
    } on AppException catch (e) {
      _log.warn('Could not remember passphrase', error: redact(e.message));
      if (ui is _GuardedInteraction) {
        ui.secretNotSaved('The passphrase of "${key.label}" was not saved. ${e.message}');
      }
    }
  }

  /// Unlocking an encrypted key (bcrypt-pbkdf) takes a third of a second or
  /// more, so it runs on another isolate and the window keeps drawing.
  Future<List<SSHKeyPair>> _decode(String pem, String passphrase) =>
      SshKeyCodec.decodeInBackground(pem, passphrase: passphrase);

  /// One connection at a time asks for a given password, so connections
  /// through the same jump host, say, are asked once.
  Future<String?> _password(SshTarget target, SshInteraction ui, _AuthState auth) =>
      _oneAtATime('password:${target.cacheKey}', ui, () => _askPassword(target, ui, auth));

  Future<String?> _askPassword(SshTarget target, SshInteraction ui, _AuthState auth) async {
    if (auth.promptCancelled) return null;
    final secondStep = !_usesKeyboardInteractive(target);
    final stored = secondStep ? null : await _storedPassword(target, auth);
    if (stored != null) {
      auth.passwordOffered = true;
      return stored;
    }
    final answer = await ui.requestPassword(
      PromptTarget(
        host: target.host,
        port: target.port,
        username: target.username,
        label: target.label,
        savedPassword: await _savedPasswordLabel(target),
        canSave: _canSavePassword(target),
        note: secondStep
            ? 'The server accepted the key and also asks for a password.'
            : auth.storeError == null
            ? null
            : 'The saved password could not be read. ${auth.storeError!.message}',
      ),
      retry: auth.isRetry,
    );
    if (answer == null) {
      auth.promptCancelled = true;
      return null;
    }
    auth.passwordOffered = true;
    auth.passwordToRemember = answer.remember ? answer.value : null;
    auth.sessionPassword = answer.value;
    if (!secondStep) await vault.cacheSessionPassword(target.cacheKey, answer.value);
    return answer.value;
  }

  Future<String?> _storedPassword(SshTarget target, _AuthState auth) async {
    if (auth.isRetry) return null; // the stored one was just rejected
    if (auth.sessionPassword != null) return auth.sessionPassword;
    if (target.credentialId != null) {
      try {
        final p = await vault.readPassword(target.credentialId!);
        if (p != null) {
          auth.usedCredentialId = target.credentialId;
          return p;
        }
      } on AppException catch (e) {
        // A locked or missing credential store: typing it still works.
        _log.warn('Could not read the saved password', error: redact(e.message));
        auth.storeError = e;
      }
    }
    return vault.sessionPassword(target.cacheKey);
  }

  Future<List<String>?> _keyboardInteractive(
    SshTarget target,
    SshInteraction ui,
    _AuthState auth,
    SSHUserInfoRequest req,
  ) async {
    if (req.prompts.isEmpty) return const [];
    if (auth.promptCancelled) return null;
    // The account's password answers its own prompt once, and not after the
    // password method was accepted: this asks for something else then. One
    // that method refused is not sent again; the user types another. (A
    // server without that method turned it away unread: it counts as new.)
    if (_usesKeyboardInteractive(target) &&
        !auth.passwordAccepted &&
        !auth.passwordPromptAnswered &&
        isAccountPasswordPrompt(req, username: target.username, host: target.host)) {
      if (auth.passwordRefused) auth.isRetry = true;
      final pw =
          await _storedPassword(target, auth) ??
          (target.authMethod == AuthMethod.password ? await _password(target, ui, auth) : null);
      if (pw != null) {
        auth.passwordOffered = auth.passwordPromptAnswered = true;
        return [pw];
      }
      if (auth.promptCancelled) return null;
    }
    final answers = await ui.keyboardInteractive(
      PromptTarget(host: target.host, port: target.port, username: target.username, label: target.label),
      req,
    );
    answers == null ? auth.promptCancelled = true : auth.promptAnswered = true;
    return answers;
  }

  /// Whether a password typed for [target] has somewhere to be saved.
  /// Servers that sign in with a key keep no password.
  bool _canSavePassword(SshTarget target) =>
      target.isSaved && _usesKeyboardInteractive(target) && (target.credentialId != null || passwordLinker != null);

  /// The name of the saved password that "save" in a prompt would change.
  Future<String?> _savedPasswordLabel(SshTarget target) async {
    if (!target.isSaved || target.credentialId == null) return null;
    try {
      return (await vault.credentials.getById(target.credentialId!))?.label;
    } on Object catch (e) {
      _log.warn('Could not read the saved password\'s name', error: e);
      return null;
    }
  }

  /// Saves the password the user asked to keep, now that it worked. It
  /// changes the server's saved password, or makes one and points the server
  /// at it.
  Future<void> _rememberPassword(SshTarget target, String password, _GuardedInteraction ui) async {
    if (!_canSavePassword(target)) return;
    try {
      final id = target.credentialId;
      final existing = id == null ? null : await vault.credentials.getById(id);
      if (existing != null) {
        // A saved password may be shared by several servers: change its
        // secret, not its name or user name, as the connection editor does.
        await vault.savePassword(
          existingId: existing.id,
          label: existing.label,
          username: existing.username,
          password: password,
        );
        return;
      }
      final linker = passwordLinker;
      if (linker == null) return;
      final saved = await vault.savePassword(label: target.label, username: target.username, password: password);
      var linked = false;
      try {
        linked = await linker.link(target, saved.id);
      } finally {
        if (!linked) await vault.deleteCredential(saved.id);
      }
      if (!linked) ui.secretNotSaved('The password for ${target.label} was not saved: its settings changed meanwhile.');
    } on Object catch (e) {
      final failure = AppException.from(e);
      _log.warn('Could not remember password', error: redact(failure.message));
      ui.secretNotSaved('The password for ${target.label} was not saved. ${failure.message}');
    }
  }

  Future<void> _markUsed(SshTarget target, _AuthState auth) async {
    final now = DateTime.now();
    if (auth.usedKeyId != null) await keys.markUsed(auth.usedKeyId!, now);
    if (auth.usedCredentialId != null) await vault.credentials.markUsed(auth.usedCredentialId!, now);
  }
}

/// What the final target's session options report: refusals while a shell
/// is set up, and what was known before any shell opened.
class _SessionSetup {
  _SessionSetup([this._onStage]);
  final void Function(SshConnectStage stage)? _onStage;

  /// Fingerprint of the final target's host key, once accepted.
  String? hostKey;

  void hostKeyAccepted(String fingerprint) {
    // Asked again when keys are renewed later; signing in happens once.
    if (hostKey == null) _onStage?.call(SshConnectStage.authenticating);
    hostKey = fingerprint;
  }

  // Synchronous, so a refusal reported while a shell is being set up
  // reaches the shell's listener before the shell call returns.
  // ignore: close_sinks, closed by the connector when the client ends or connecting fails
  final notices = StreamController<SessionSetupNotice>.broadcast(sync: true);
  final early = <SessionSetupNotice>{};
}

/// An [SSHClient] that stops offering keyboard-interactive while
/// [noMorePrompts] says so. A server that refused the only key would
/// otherwise start asking questions nobody answers, and count one more
/// failed login.
class _AuthClient extends SSHClient {
  _AuthClient(
    super.socket, {
    required super.username,
    required super.ident,
    required super.algorithms,
    required super.keepAliveInterval,
    required super.identities,
    required super.agentHandler,
    required super.pipelineChannelRequests,
    required super.printDebug,
    required super.onVerifyHostKey,
    required super.onPasswordRequest,
    required super.onUserInfoRequest,
    required super.onUserauthBanner,
    required this._onAuthTrace,
    required this._tracing,
    required this.noMorePrompts,
  });

  final void Function(String?) _onAuthTrace;
  final bool Function() _tracing;

  /// Only while signing in: describing every message of a transfer would
  /// slow it down.
  @override
  SSHPrintHandler? get printTrace => _tracing() ? _onAuthTrace : null;

  final bool Function() noMorePrompts;

  @override
  SSHUserInfoRequestHandler? get onUserInfoRequest => noMorePrompts() ? null : super.onUserInfoRequest;
}

/// What happened while signing in to one hop, on one connection.
class _AuthState {
  _AuthState({this.isRetry = false, this.sessionPassword, this.passwordToRemember});

  /// The state for another attempt. A password the server refused is asked
  /// again; one it took is used again.
  _AuthState next({required bool passwordRejected}) => passwordRejected
      ? _AuthState(isRetry: true)
      : _AuthState(sessionPassword: sessionPassword, passwordToRemember: passwordToRemember);

  /// The password sent last was refused.
  bool isRetry;
  bool passwordOffered = false;

  /// Keyboard-interactive asked for the account's password and got it.
  bool passwordPromptAnswered = false;

  /// The server read the password sent with the password method, and
  /// refused it.
  bool passwordRefused = false;

  /// Signing in has begun: the handshake is over.
  bool started = false;

  /// Signed in.
  bool done = false;

  /// The user answered, or cancelled, a prompt of this connection other
  /// than the account's password.
  bool promptAnswered = false;
  bool promptCancelled = false;
  String? passwordToRemember;
  String? sessionPassword;
  String? usedKeyId;
  String? usedCredentialId;
  AppException? keyError;

  /// The saved password could not be read.
  AppException? storeError;

  /// Methods the server took when it wanted more than one.
  final accepted = <String>{};
  bool get passwordAccepted => accepted.contains('password');

  /// Which methods the server takes is told only here. [message] may hold
  /// the password on its way out: nothing of it is kept.
  void onTrace(String? message) {
    if (message == null || !passwordOffered || !message.startsWith('<- ')) return;
    final methods = _failure.firstMatch(message)?.group(1);
    if (methods != null && methods.split(', ').contains('password')) passwordRefused = true;
  }

  static final _failure = RegExp(r'SSH_Message_Userauth_Failure\(methodsLeft: \[([^\]]*)\], partialSuccess: false\)$');

  /// The library tells of an accepted step only here.
  void onDebug(String? message) {
    if (message == 'SSHClient._tryNextAuthenticationMethod') started = true;
    const mark = 'Authentication partially succeeded with ';
    if (message != null && message.startsWith(mark)) accepted.add(message.substring(mark.length).toLowerCase());
  }
}

class _NoCommonMac implements Exception {
  const _NoCommonMac();
}

/// Connection timeout that does not count time spent waiting for the user
/// (host-key confirmation, password prompts).
class _Watchdog {
  _Watchdog(this.timeout);
  final Duration timeout;
  Timer? _timer;
  void Function()? _onFire;
  bool fired = false;
  bool _stopped = false;

  void start(void Function() onFire) {
    _onFire = onFire;
    _arm();
  }

  void _arm() {
    _timer?.cancel();
    if (_stopped) return;
    _timer = Timer(timeout, () {
      fired = true;
      _onFire?.call();
    });
  }

  void pause() => _timer?.cancel();
  void resume() => _arm();

  void stop() {
    _stopped = true;
    _timer?.cancel();
  }
}

/// Stops a clock while the user is answering a prompt: thinking time is
/// neither a connection timeout nor handshake latency.
class _PromptGuard {
  _PromptGuard(this._pause, this._resume);
  final void Function() _pause;
  final void Function() _resume;

  /// Overlapping pauses (a prompt while a key waits for a touch) resume
  /// the clock only when the last one ends.
  int _depth = 0;

  void pause() {
    if (_depth++ == 0) _pause();
  }

  void resume() {
    if (_depth == 0) return;
    if (--_depth == 0) _resume();
  }

  Future<T> run<T>(Future<T> Function() body) async {
    pause();
    try {
      return await body();
    } finally {
      resume();
    }
  }
}

/// Asks with the clocks stopped, and not at all once the user has cancelled.
class _GuardedInteraction implements SshInteraction, SaveFailureListener {
  _GuardedInteraction(this._inner, this.guard, [this._cancellation]);
  final SshInteraction _inner;
  final _PromptGuard guard;
  final ConnectCancellation? _cancellation;

  Future<T> _ask<T>(T cancelled, Future<T> Function() ask) =>
      _cancellation?.isCancelled == true ? Future.value(cancelled) : guard.run(ask);

  @override
  Future<HostKeyDecision> confirmHostKey(HostKeyPromptRequest request) =>
      _ask(HostKeyDecision.reject, () => _inner.confirmHostKey(request));

  @override
  Future<List<String>?> keyboardInteractive(PromptTarget target, SSHUserInfoRequest request) =>
      _ask(null, () => _inner.keyboardInteractive(target, request));

  @override
  Future<SecretAnswer?> requestPassphrase(String keyLabel, {bool retry = false}) =>
      _ask(null, () => _inner.requestPassphrase(keyLabel, retry: retry));

  @override
  Future<SecretAnswer?> requestPassword(PromptTarget target, {bool retry = false}) =>
      _ask(null, () => _inner.requestPassword(target, retry: retry));

  @override
  Future<AgentUseDecision> confirmAgentUse(AgentUseRequest request) =>
      _ask(AgentUseDecision.deny, () => _inner.confirmAgentUse(request));

  @override
  void secretNotSaved(String message) {
    if (_inner case final SaveFailureListener listener) listener.secretNotSaved(message);
  }

  /// The clock stays stopped until the notice is taken away.
  @override
  void Function() securityKeyPresence(SecurityKeyRequest request) {
    guard.pause();
    final dismissInner = _inner.securityKeyPresence(request);
    var done = false;
    return () {
      if (done) return;
      done = true;
      try {
        dismissInner();
      } finally {
        guard.resume();
      }
    };
  }
}
