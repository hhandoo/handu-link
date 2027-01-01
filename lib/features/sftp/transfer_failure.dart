import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';

import '../../core/errors/app_exception.dart';
import '../../core/security/redaction.dart';
import '../../core/utilities/format.dart';
import '../../domain/entities/transfer.dart';

/// Why a transfer, or one file of it, stopped: in plain words, with what to
/// do about it and the technical detail for those who want it.
class TransferFailure implements Exception {
  TransferFailure(this.kind, String message, {this._action, String? detail})
    : message = redact(message),
      detail = detail == null ? null : redact(detail);

  final TransferFailureKind kind;

  /// What happened, for the user.
  final String message;
  final String? _action;

  /// What the library or the system said, secrets removed.
  final String? detail;

  /// What the user can do; empty when there is nothing sensible to suggest.
  String get action => _action ?? _suggestions[kind] ?? '';

  static const _suggestions = {
    TransferFailureKind.connectionLost: 'It continues where it stopped once the server can be reached again.',
    TransferFailureKind.disconnected: 'Resume to connect again and continue where it stopped.',
    TransferFailureKind.timeout: 'Check the network, then resume.',
    TransferFailureKind.authentication: 'Check the login of the saved connection, then resume.',
    TransferFailureKind.signInNeeded: 'Resume to sign in and continue.',
    TransferFailureKind.hostKey: 'Make sure this is the right server before you accept its key, then resume.',
    TransferFailureKind.serverChanged: 'Check the saved connection. Resume only if this is still the right server.',
    TransferFailureKind.notSaved: 'Connect to the server again to continue.',
    TransferFailureKind.appClosed: 'Resume to continue where it stopped.',
    TransferFailureKind.notFound: 'Check that it is still there, then retry.',
    TransferFailureKind.permissionDenied: 'Check the permissions, or sign in with another account.',
    TransferFailureKind.noSpace: 'Free some space, then retry: what has arrived is kept.',
    TransferFailureKind.sourceChanged: 'Restart to copy the new version from the beginning.',
    TransferFailureKind.destinationChanged: 'Nothing there was changed. Compare the folders again to decide.',
    TransferFailureKind.damagedPartial: 'Restart to copy it from the beginning.',
    TransferFailureKind.checksumMismatch: 'Restart to copy it again. The destination was not changed.',
    TransferFailureKind.exists: 'Choose whether to replace it, keep both or skip it.',
    TransferFailureKind.localWrite: 'Check the folder and its permissions, then retry.',
    TransferFailureKind.localRead: 'Check the file and its permissions, then retry.',
    TransferFailureKind.partly: 'Retry copies only the files that failed.',
  };

  /// Continuing from the partial file makes no sense: only starting over.
  bool get needsRestart =>
      kind == TransferFailureKind.sourceChanged ||
      kind == TransferFailureKind.damagedPartial ||
      kind == TransferFailureKind.checksumMismatch;

  /// The connection or its SFTP session is gone.
  bool get isConnectionLoss => kind == TransferFailureKind.connectionLost;

  /// Ends the whole transfer; anything else concerns one file, and the
  /// others of its folder still go on.
  bool get endsTransfer => isConnectionLoss || kind == TransferFailureKind.noSpace;

  /// Nothing goes on until the user does something.
  bool get needsAttention => switch (kind) {
    TransferFailureKind.authentication ||
    TransferFailureKind.signInNeeded ||
    TransferFailureKind.hostKey ||
    TransferFailureKind.serverChanged ||
    TransferFailureKind.notSaved ||
    TransferFailureKind.exists => true,
    _ => false,
  };

  @override
  String toString() => message;

  /// Explains [error]. [direction] tells which side a local error is about;
  /// [name] is the file being copied.
  static TransferFailure from(Object error, {required TransferDirection direction, String? name}) {
    if (error is TransferFailure) return error;
    final what = name == null || name.isEmpty ? 'the file' : printable(name);
    final detail = '$error';
    TransferFailure make(TransferFailureKind kind, String message) => TransferFailure(kind, message, detail: detail);

    if (error is AppException) {
      final cause = error.cause;
      if (cause is SftpError || cause is SSHStateError || cause is SSHSocketError) {
        return from(cause!, direction: direction, name: name);
      }
      final kind = switch (error.kind) {
        FailureKind.disconnected || FailureKind.network => TransferFailureKind.connectionLost,
        FailureKind.timeout => TransferFailureKind.timeout,
        FailureKind.authentication ||
        FailureKind.keyPassphrase ||
        FailureKind.keyDecode => TransferFailureKind.authentication,
        FailureKind.hostKeyChanged || FailureKind.hostKeyRejected => TransferFailureKind.hostKey,
        FailureKind.validation => TransferFailureKind.invalid,
        FailureKind.notFound => TransferFailureKind.notFound,
        FailureKind.sftp || FailureKind.unsupported => TransferFailureKind.server,
        FailureKind.storage => TransferFailureKind.localWrite,
        _ => TransferFailureKind.unknown,
      };
      return TransferFailure(kind, error.message, action: error.hint, detail: cause == null ? null : '$cause');
    }
    if (error is SftpStatusError) {
      return switch (error.code) {
        SftpStatusCode.noSuchFile => make(TransferFailureKind.notFound, 'The server has no $what.'),
        SftpStatusCode.permissionDenied => make(
          TransferFailureKind.permissionDenied,
          'The server refused access to $what.',
        ),
        SftpStatusCode.noConnection ||
        SftpStatusCode.connectionLost => make(TransferFailureKind.connectionLost, 'The connection was lost.'),
        _ => make(TransferFailureKind.server, 'The server reported an error for $what: ${error.message}'),
      };
    }
    if (isChannelGone(error)) return make(TransferFailureKind.connectionLost, 'The connection was lost.');
    if (error is SftpError) return make(TransferFailureKind.server, 'The server answered $what in an unexpected way.');
    if (error is TimeoutException) return make(TransferFailureKind.timeout, 'The server did not answer in time.');
    if (error is FileSystemException) {
      if (isDiskFull(error)) return make(TransferFailureKind.noSpace, 'This computer has no space left for $what.');
      final code = error.osError?.errorCode;
      final reading = direction == TransferDirection.upload;
      if (code == 2 || (Platform.isWindows && code == 3)) {
        return make(TransferFailureKind.notFound, 'This computer has no $what any more.');
      }
      if (code == 13 || code == 1 || (Platform.isWindows && code == 5)) {
        return make(
          reading ? TransferFailureKind.localRead : TransferFailureKind.localWrite,
          'This computer refused to ${reading ? 'read' : 'write'} $what.',
        );
      }
      final reason = error.osError?.message ?? error.message;
      return make(
        reading ? TransferFailureKind.localRead : TransferFailureKind.localWrite,
        'Could not ${reading ? 'read' : 'write'} $what: $reason',
      );
    }
    return make(TransferFailureKind.unknown, 'Something unexpected stopped $what: $error');
  }

  /// Whether [error] means that the SFTP channel, or the connection under
  /// it, has ended: nothing more can be asked through that client.
  static bool isChannelGone(Object error) =>
      error is SftpAbortError || error is SSHStateError || error is SSHSocketError || error is SSHDisconnectError;

  /// ENOSPC, EDQUOT or a file size limit; on Windows, disk full.
  static bool isDiskFull(FileSystemException e) {
    final code = e.osError?.errorCode;
    if (Platform.isWindows) return code == 112 || code == 39;
    return code == 28 || code == 27 || code == (Platform.isMacOS ? 69 : 122);
  }
}
