import '../../domain/entities/entities.dart';

/// How transfers run, from the app's settings.
class TransferSettings {
  const TransferSettings({
    this.maxConcurrent = 2,
    this.maxDownloads,
    this.maxUploads,
    this.autoReconnect = true,
    this.reconnectAttempts = 10,
    this.reconnectDelay = const Duration(seconds: 2),
    this.autoResume = true,
    this.keepFailed = true,
    this.options = const TransferOptions(),
  });

  factory TransferSettings.of(AppSettings s) => TransferSettings(
    maxConcurrent: s.transferConcurrency,
    maxDownloads: s.transferMaxDownloads,
    maxUploads: s.transferMaxUploads,
    autoReconnect: s.transferAutoReconnect,
    reconnectAttempts: s.transferReconnectAttempts,
    reconnectDelay: Duration(seconds: s.transferReconnectDelaySeconds),
    autoResume: s.transferAutoResume,
    keepFailed: s.transferKeepFailed,
    options: TransferOptions(
      preserveTimestamps: s.sftpPreserveTimestamps,
      preservePermissions: s.transferPreservePermissions,
      verifyChecksum: s.transferVerifyChecksum,
    ),
  );

  /// How many transfers run at once, and of those, how many downloads and
  /// uploads (null: as many as fit).
  final int maxConcurrent;
  final int? maxDownloads;
  final int? maxUploads;

  /// Connect again by itself after a connection dropped, so many times, the
  /// first time after [reconnectDelay].
  final bool autoReconnect;
  final int reconnectAttempts;
  final Duration reconnectDelay;

  /// Go on by itself once there is a connection again.
  final bool autoResume;

  /// Keep failed transfers in the list.
  final bool keepFailed;

  /// For transfers whose caller does not say otherwise. What to do with
  /// files that exist is asked before a transfer is added, so the policy
  /// here is not the one in the app's settings.
  final TransferOptions options;

  int limitFor(TransferDirection direction) =>
      (direction == TransferDirection.upload ? maxUploads : maxDownloads) ?? maxConcurrent;

  TransferSettings copyWith({int? maxConcurrent}) => TransferSettings(
    maxConcurrent: maxConcurrent ?? this.maxConcurrent,
    maxDownloads: maxDownloads,
    maxUploads: maxUploads,
    autoReconnect: autoReconnect,
    reconnectAttempts: reconnectAttempts,
    reconnectDelay: reconnectDelay,
    autoResume: autoResume,
    keepFailed: keepFailed,
    options: options,
  );
}
