import 'package:drift/drift.dart';

/// Drift table definitions.
///
/// Security rule: no column in this file may hold a password, passphrase or
/// private key. Secret material lives in the OS credential store and tables
/// only keep opaque references (`*_ref` columns).

@DataClassName('ConnectionGroupRow')
@TableIndex(name: 'idx_groups_parent', columns: {#parentId})
class ConnectionGroups extends Table {
  TextColumn get id => text()();
  TextColumn get name => text().withLength(min: 1, max: 200)();
  TextColumn get parentId => text().nullable().references(ConnectionGroups, #id, onDelete: KeyAction.setNull)();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  IntColumn get color => integer().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

@DataClassName('CredentialRow')
class Credentials extends Table {
  TextColumn get id => text()();
  TextColumn get label => text().withLength(min: 1, max: 200)();
  TextColumn get username => text().withDefault(const Constant(''))();
  TextColumn get secretRef => text().unique()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get lastUsedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

@DataClassName('SshKeyRow')
class SshKeys extends Table {
  TextColumn get id => text()();
  TextColumn get label => text().withLength(min: 1, max: 200)();
  TextColumn get algorithm => text()();
  TextColumn get publicKey => text()();
  TextColumn get fingerprint => text()();
  TextColumn get comment => text().withDefault(const Constant(''))();
  BoolColumn get encrypted => boolean()();
  TextColumn get privateKeyRef => text().unique()();
  TextColumn get passphraseRef => text().nullable()();
  TextColumn get source => text().withDefault(const Constant('imported'))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get lastUsedAt => dateTime().nullable()();

  /// An OpenSSH user certificate for the key, one line. Public. Schema v4.
  TextColumn get certificate => text().nullable()();

  /// A certificate file read at every connection. Schema v4.
  TextColumn get certificatePath => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

@DataClassName('TerminalProfileRow')
class TerminalProfiles extends Table {
  TextColumn get id => text()();
  TextColumn get name => text()();

  /// JSON-encoded profile options.
  TextColumn get config => text()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

@DataClassName('ConnectionRow')
@TableIndex(name: 'idx_connections_group', columns: {#groupId})
@TableIndex(name: 'idx_connections_favorite', columns: {#favorite})
@TableIndex(name: 'idx_connections_last_connected', columns: {#lastConnectedAt})
class Connections extends Table {
  TextColumn get id => text()();
  TextColumn get name => text().withLength(min: 1, max: 200)();
  TextColumn get host => text().withLength(min: 1, max: 255)();
  IntColumn get port => integer().withDefault(const Constant(22))();
  TextColumn get username => text().withDefault(const Constant(''))();
  TextColumn get description => text().withDefault(const Constant(''))();
  TextColumn get groupId => text().nullable().references(ConnectionGroups, #id, onDelete: KeyAction.setNull)();

  /// JSON array of strings.
  TextColumn get tags => text().withDefault(const Constant('[]'))();
  TextColumn get authMethod => text()();
  TextColumn get credentialId => text().nullable().references(Credentials, #id, onDelete: KeyAction.setNull)();
  TextColumn get keyId => text().nullable().references(SshKeys, #id, onDelete: KeyAction.setNull)();
  TextColumn get terminalProfileId =>
      text().nullable().references(TerminalProfiles, #id, onDelete: KeyAction.setNull)();
  TextColumn get startupCommand => text().withDefault(const Constant(''))();
  IntColumn get connectTimeoutSeconds => integer().withDefault(const Constant(15))();
  IntColumn get keepAliveSeconds => integer().withDefault(const Constant(30))();
  BoolColumn get compression => boolean().withDefault(const Constant(false))();
  TextColumn get jumpHostId => text().nullable().references(Connections, #id, onDelete: KeyAction.setNull)();
  TextColumn get proxyJump => text().withDefault(const Constant(''))();
  TextColumn get environment => text().withDefault(const Constant('none'))();

  /// `ExecutionPolicy` name: what the app may run here without a terminal.
  /// Added in schema v2.
  TextColumn get executionPolicy => text().withDefault(const Constant('approval'))();

  /// JSON object of string → string.
  TextColumn get metadata => text().withDefault(const Constant('{}'))();
  BoolColumn get favorite => boolean().withDefault(const Constant(false))();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get lastConnectedAt => dateTime().nullable()();
  IntColumn get connectCount => integer().withDefault(const Constant(0))();

  /// `AgentForwarding` name. Schema v4; 'off' for existing rows.
  TextColumn get agentForwarding => text().withDefault(const Constant('off'))();

  /// A saved proxy to connect through. Schema v4.
  TextColumn get proxyId => text().nullable().references(NetworkProxies, #id, onDelete: KeyAction.restrict)();

  /// JSON array of `ConnectionEnvVar`; secret values are stored empty (they
  /// live in the credential store). Schema v4.
  TextColumn get envVars => text().withDefault(const Constant('[]'))();

  /// Offer only this agent key (`SHA256:` fingerprint). Schema v4.
  TextColumn get agentKeyFingerprint => text().nullable()();

  /// JSON array of `InheritableField` names taken from the group. Schema v4;
  /// empty, so nothing is inherited, for existing rows.
  TextColumn get inheritedFields => text().withDefault(const Constant('[]'))();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

@DataClassName('KnownHostRow')
@TableIndex(name: 'idx_known_hosts_pattern', columns: {#hostPattern})
class KnownHosts extends Table {
  TextColumn get id => text()();
  TextColumn get hostPattern => text()();
  TextColumn get keyType => text()();
  TextColumn get fingerprint => text()();
  TextColumn get publicKeyBase64 => text().nullable()();
  TextColumn get comment => text().withDefault(const Constant(''))();
  TextColumn get source => text().withDefault(const Constant('user'))();
  BoolColumn get revoked => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get lastSeenAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

@DataClassName('SessionHistoryRow')
@TableIndex(name: 'idx_history_connection', columns: {#connectionId, #startedAt})
@TableIndex(name: 'idx_history_started', columns: {#startedAt})
class SessionHistory extends Table {
  TextColumn get id => text()();
  TextColumn get connectionId => text().nullable().references(Connections, #id, onDelete: KeyAction.setNull)();
  TextColumn get host => text()();
  IntColumn get port => integer()();
  TextColumn get username => text()();
  DateTimeColumn get startedAt => dateTime()();
  DateTimeColumn get endedAt => dateTime().nullable()();
  TextColumn get outcome => text()();
  TextColumn get errorMessage => text().nullable()();
  IntColumn get latencyMs => integer().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

@DataClassName('PortForwardRow')
@TableIndex(name: 'idx_forwards_connection', columns: {#connectionId})
class PortForwards extends Table {
  TextColumn get id => text()();
  TextColumn get connectionId => text().references(Connections, #id, onDelete: KeyAction.cascade)();
  TextColumn get name => text().withDefault(const Constant(''))();
  TextColumn get type => text()();
  TextColumn get bindHost => text()();
  IntColumn get bindPort => integer()();
  TextColumn get targetHost => text().withDefault(const Constant(''))();
  IntColumn get targetPort => integer().withDefault(const Constant(0))();
  BoolColumn get autoStart => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

@DataClassName('SnippetRow')
@TableIndex(name: 'idx_snippets_folder', columns: {#folder})
class Snippets extends Table {
  TextColumn get id => text()();
  TextColumn get name => text().withLength(min: 1, max: 200)();
  TextColumn get command => text()();
  TextColumn get description => text().withDefault(const Constant(''))();
  TextColumn get folder => text().withDefault(const Constant(''))();
  TextColumn get tags => text().withDefault(const Constant('[]'))();
  BoolColumn get alwaysConfirm => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  IntColumn get useCount => integer().withDefault(const Constant(0))();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

@DataClassName('SettingRow')
class AppSettingsTable extends Table {
  @override
  String get tableName => 'app_settings';

  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column<Object>> get primaryKey => {key};
}

// ------------------------------------------------------------------ schema v2

/// The local activity history: what was done, to which server, and how it
/// ended. Summaries and details are redacted before they are written.
@DataClassName('ActivityEventRow')
@TableIndex(name: 'idx_activity_at', columns: {#at})
@TableIndex(name: 'idx_activity_category', columns: {#category, #at})
@TableIndex(name: 'idx_activity_connection', columns: {#connectionId, #at})
class ActivityEvents extends Table {
  IntColumn get id => integer().autoIncrement()();
  DateTimeColumn get at => dateTime()();
  TextColumn get category => text()();
  TextColumn get action => text()();
  TextColumn get outcome => text()();
  TextColumn get connectionId => text().nullable().references(Connections, #id, onDelete: KeyAction.setNull)();

  /// What the action was applied to, for display: `deploy@web-1:22`, a path.
  TextColumn get target => text().withDefault(const Constant(''))();
  TextColumn get summary => text()();

  /// JSON object of string → string.
  TextColumn get details => text().withDefault(const Constant('{}'))();
  IntColumn get durationMs => integer().nullable()();
  TextColumn get jobId => text().nullable()();
}

/// Background jobs. Parameters and results are JSON without secrets.
@DataClassName('JobRow')
@TableIndex(name: 'idx_jobs_state', columns: {#state})
@TableIndex(name: 'idx_jobs_created', columns: {#createdAt})
class Jobs extends Table {
  TextColumn get id => text()();
  TextColumn get kind => text()();
  TextColumn get title => text()();
  TextColumn get state => text()();
  TextColumn get executionMode => text()();
  TextColumn get connectionId => text().nullable().references(Connections, #id, onDelete: KeyAction.setNull)();
  TextColumn get params => text().withDefault(const Constant('{}'))();
  TextColumn get result => text().nullable()();
  RealColumn get progress => real().nullable()();
  TextColumn get progressLabel => text().withDefault(const Constant(''))();
  IntColumn get attempts => integer().withDefault(const Constant(0))();
  IntColumn get maxAttempts => integer().withDefault(const Constant(1))();
  IntColumn get timeoutSeconds => integer().nullable()();
  BoolColumn get idempotent => boolean().withDefault(const Constant(false))();
  TextColumn get errorMessage => text().nullable()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get startedAt => dateTime().nullable()();
  DateTimeColumn get finishedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

/// Output and progress messages of a job, redacted.
@DataClassName('JobLogRow')
@TableIndex(name: 'idx_job_logs_job', columns: {#jobId, #id})
@TableIndex(name: 'idx_job_logs_at', columns: {#at})
class JobLogs extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get jobId => text().references(Jobs, #id, onDelete: KeyAction.cascade)();
  DateTimeColumn get at => dateTime()();
  TextColumn get level => text()();
  TextColumn get message => text()();
}

/// Server monitoring samples, one row per sample of a server.
@DataClassName('MetricSampleRow')
@TableIndex(name: 'idx_metrics_connection', columns: {#connectionId, #at})
@TableIndex(name: 'idx_metrics_at', columns: {#at})
class MetricSamples extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get connectionId => text().references(Connections, #id, onDelete: KeyAction.cascade)();
  DateTimeColumn get at => dateTime()();

  /// CPU busy time, percent of all cores.
  RealColumn get cpuPercent => real().nullable()();
  IntColumn get memoryUsed => integer().nullable()();
  IntColumn get memoryTotal => integer().nullable()();
  IntColumn get swapUsed => integer().nullable()();
  IntColumn get swapTotal => integer().nullable()();
  RealColumn get load1 => real().nullable()();
  RealColumn get load5 => real().nullable()();
  RealColumn get load15 => real().nullable()();

  /// Bytes per second received and sent, each packet counted once: network
  /// cards only (see `ServerReadings.countsTowardsTotal`), not loopback,
  /// bridges, or container, tunnel, VPN and bond interfaces.
  RealColumn get networkRx => real().nullable()();
  RealColumn get networkTx => real().nullable()();

  /// JSON: per-filesystem use, per-interface rates, temperatures.
  TextColumn get extra => text().withDefault(const Constant('{}'))();
}

/// Saved connections that are not SSH servers (HTTP services, Telnet, VNC,
/// RDP, serial lines, databases). Options are JSON without secrets;
/// passwords live in the OS credential store behind [credentialId].
@DataClassName('EndpointRow')
@TableIndex(name: 'idx_endpoints_group', columns: {#groupId})
class Endpoints extends Table {
  TextColumn get id => text()();
  TextColumn get name => text().withLength(min: 1, max: 200)();
  TextColumn get protocol => text()();
  TextColumn get host => text().withDefault(const Constant(''))();
  IntColumn get port => integer().nullable()();
  TextColumn get username => text().withDefault(const Constant(''))();
  TextColumn get credentialId => text().nullable().references(Credentials, #id, onDelete: KeyAction.setNull)();

  /// An SSH connection to tunnel through.
  TextColumn get viaConnectionId => text().nullable().references(Connections, #id, onDelete: KeyAction.setNull)();
  TextColumn get groupId => text().nullable().references(ConnectionGroups, #id, onDelete: KeyAction.setNull)();
  TextColumn get tags => text().withDefault(const Constant('[]'))();
  TextColumn get options => text().withDefault(const Constant('{}'))();
  TextColumn get description => text().withDefault(const Constant(''))();
  BoolColumn get favorite => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get lastUsedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

/// Saved SFTP servers (schema v3). A table of their own: an SFTP server is
/// never an SSH connection record and the two are created, changed and
/// deleted independently. Options are JSON without secrets; passwords and
/// keys live in the OS credential store behind [credentialId] and [keyId].
@DataClassName('SftpConnectionRow')
@TableIndex(name: 'idx_sftp_connections_group', columns: {#groupId})
class SftpConnections extends Table {
  TextColumn get id => text()();
  TextColumn get name => text().withLength(min: 1, max: 200)();
  TextColumn get host => text().withLength(min: 1, max: 255)();
  IntColumn get port => integer().withDefault(const Constant(22))();
  TextColumn get username => text().withDefault(const Constant(''))();
  TextColumn get description => text().withDefault(const Constant(''))();
  TextColumn get groupId => text().nullable().references(ConnectionGroups, #id, onDelete: KeyAction.setNull)();
  TextColumn get tags => text().withDefault(const Constant('[]'))();
  TextColumn get authMethod => text()();
  TextColumn get credentialId => text().nullable().references(Credentials, #id, onDelete: KeyAction.setNull)();
  TextColumn get keyId => text().nullable().references(SshKeys, #id, onDelete: KeyAction.setNull)();
  IntColumn get connectTimeoutSeconds => integer().withDefault(const Constant(15))();
  IntColumn get keepAliveSeconds => integer().withDefault(const Constant(30))();

  /// An SSH connection to reach this server through.
  TextColumn get jumpHostId => text().nullable().references(Connections, #id, onDelete: KeyAction.setNull)();

  /// JSON: start folders and transfer preferences.
  TextColumn get options => text().withDefault(const Constant('{}'))();
  BoolColumn get favorite => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get lastConnectedAt => dateTime().nullable()();
  IntColumn get connectCount => integer().withDefault(const Constant(0))();

  /// A saved proxy to connect through. Schema v4.
  TextColumn get proxyId => text().nullable().references(NetworkProxies, #id, onDelete: KeyAction.restrict)();

  /// Offer only this agent key (`SHA256:` fingerprint). Schema v4.
  TextColumn get agentKeyFingerprint => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

// ------------------------------------------------------------------ schema v4

/// Saved SOCKS5 and HTTP CONNECT proxies. The password, if any, is an
/// ordinary saved credential.
@DataClassName('NetworkProxyRow')
class NetworkProxies extends Table {
  TextColumn get id => text()();
  TextColumn get name => text().withLength(min: 1, max: 200)();

  /// `socks5` or `http`.
  TextColumn get type => text()();
  TextColumn get host => text().withLength(min: 1, max: 255)();
  IntColumn get port => integer()();
  TextColumn get username => text().withDefault(const Constant(''))();
  TextColumn get credentialId => text().nullable().references(Credentials, #id, onDelete: KeyAction.setNull)();
  BoolColumn get remoteDns => boolean().withDefault(const Constant(true))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

/// Settings a group gives its connections (`GroupDefaults`). One row per
/// group that sets anything; null columns set nothing. Deleted with the
/// group.
@DataClassName('GroupSettingsRow')
class ConnectionGroupSettings extends Table {
  TextColumn get groupId => text().references(ConnectionGroups, #id, onDelete: KeyAction.cascade)();
  TextColumn get username => text().nullable()();
  IntColumn get port => integer().nullable()();
  TextColumn get authMethod => text().nullable()();
  TextColumn get credentialId => text().nullable().references(Credentials, #id, onDelete: KeyAction.setNull)();
  TextColumn get keyId => text().nullable().references(SshKeys, #id, onDelete: KeyAction.setNull)();
  TextColumn get jumpHostId => text().nullable().references(Connections, #id, onDelete: KeyAction.setNull)();
  TextColumn get proxyJump => text().nullable()();
  TextColumn get proxyId => text().nullable().references(NetworkProxies, #id, onDelete: KeyAction.restrict)();
  IntColumn get connectTimeoutSeconds => integer().nullable()();
  IntColumn get keepAliveSeconds => integer().nullable()();
  BoolColumn get compression => boolean().nullable()();
  TextColumn get terminalProfileId =>
      text().nullable().references(TerminalProfiles, #id, onDelete: KeyAction.setNull)();
  TextColumn get startupCommand => text().nullable()();
  TextColumn get executionPolicy => text().nullable()();
  TextColumn get environment => text().nullable()();

  /// `AgentForwarding` name.
  TextColumn get agentForwarding => text().nullable()();

  /// JSON array of `ConnectionEnvVar`, secret values empty.
  TextColumn get envVars => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {groupId};
}

/// Typed commands, one row per distinct command and server, only for
/// servers where the user turned history on. [sealed] is the command
/// encrypted with AES-256-GCM; [digest] is a keyed HMAC used to find
/// repeats, so the table holds nothing that can be looked up or read
/// without the key in the credential store.
@DataClassName('CommandHistoryRow')
@TableIndex(name: 'idx_command_history_connection', columns: {#connectionId, #lastUsedAt})
class CommandHistory extends Table {
  @override
  String get tableName => 'command_history';

  IntColumn get id => integer().autoIncrement()();
  TextColumn get connectionId => text().references(Connections, #id, onDelete: KeyAction.cascade)();
  TextColumn get digest => text()();
  BlobColumn get sealed => blob()();
  IntColumn get useCount => integer().withDefault(const Constant(1))();
  DateTimeColumn get firstUsedAt => dateTime()();
  DateTimeColumn get lastUsedAt => dateTime()();

  @override
  List<Set<Column<Object>>> get uniqueKeys => [
    {connectionId, digest},
  ];
}

// ------------------------------------------------------------------ schema v5

/// Uploads and downloads that are waiting, running, stopped or recently
/// finished, so that one interrupted by a dropped connection, a crash or a
/// restart continues. Names the server by saved record and by address, and
/// holds no secret: signing in again uses the saved connection.
@DataClassName('TransferRow')
@TableIndex(name: 'idx_transfers_position', columns: {#position})
class Transfers extends Table {
  TextColumn get id => text()();

  /// `upload` or `download`.
  TextColumn get direction => text()();
  BoolColumn get isDirectory => boolean()();
  TextColumn get localPath => text()();
  TextColumn get remotePath => text()();

  /// `TransferStatus` name.
  TextColumn get status => text()();

  /// The saved SSH connection or SFTP server; both null for a quick
  /// connection, or once the record is deleted.
  TextColumn get connectionId => text().nullable().references(Connections, #id, onDelete: KeyAction.setNull)();
  TextColumn get sftpConnectionId => text().nullable().references(SftpConnections, #id, onDelete: KeyAction.setNull)();
  TextColumn get serverLabel => text()();
  TextColumn get host => text()();
  IntColumn get port => integer()();
  TextColumn get username => text()();

  /// `SHA256:` fingerprint of the key the server showed when the transfer
  /// started. A transfer never continues by itself on a server with another.
  TextColumn get hostKey => text().nullable()();

  /// Order in the queue, lowest first, within a [priority].
  IntColumn get position => integer()();
  IntColumn get priority => integer().withDefault(const Constant(0))();
  IntColumn get totalBytes => integer().withDefault(const Constant(0))();
  IntColumn get transferredBytes => integer().withDefault(const Constant(0))();
  IntColumn get filesTotal => integer().withDefault(const Constant(0))();
  IntColumn get filesDone => integer().withDefault(const Constant(0))();

  /// The folder has been listed: `transfer_files` holds all of it.
  BoolColumn get planned => boolean().withDefault(const Constant(false))();

  /// JSON: conflict policy, what to preserve and verify, and what is worth
  /// saying about the result.
  TextColumn get options => text().withDefault(const Constant('{}'))();
  IntColumn get retryCount => integer().withDefault(const Constant(0))();

  /// Time spent moving bytes, waiting left out.
  IntColumn get activeMs => integer().withDefault(const Constant(0))();

  /// Why it stopped: a `TransferFailureKind` name, the message shown, and
  /// the redacted technical detail.
  TextColumn get failureKind => text().nullable()();
  TextColumn get failureMessage => text().nullable()();
  TextColumn get failureDetail => text().nullable()();

  /// A cancelled transfer whose partial file on the server could not be
  /// removed yet, because the connection was gone.
  BoolColumn get discardPending => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get startedAt => dateTime().nullable()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get finishedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {id};
}

/// The files and folders of a transfer: one row for a single file, all of
/// them for a folder. [path] is relative to the transferred folder, with
/// `/` between names; empty for the item itself.
@DataClassName('TransferFileRow')
class TransferFiles extends Table {
  TextColumn get transferId => text().references(Transfers, #id, onDelete: KeyAction.cascade)();
  IntColumn get seq => integer()();
  TextColumn get path => text()();
  BoolColumn get isDirectory => boolean().withDefault(const Constant(false))();

  /// `TransferFileStatus` name.
  TextColumn get status => text()();

  /// The source as it was when copying began; compared before continuing.
  IntColumn get size => integer().withDefault(const Constant(0))();

  /// Seconds since the epoch; null when the server does not tell.
  IntColumn get modified => integer().nullable()();

  /// The permissions the finished file gets; null leaves the default.
  IntColumn get mode => integer().nullable()();
  IntColumn get transferred => integer().withDefault(const Constant(0))();

  /// How much was forced to disk: safe even after a power cut.
  IntColumn get synced => integer().withDefault(const Constant(0))();

  /// Replacing what is at the destination was agreed to.
  BoolColumn get replaces => boolean().withDefault(const Constant(false))();

  /// The name used instead of the source's, when both files are kept.
  TextColumn get targetName => text().nullable()();

  /// Set when continuing a file that was at the destination already: its
  /// length then. It is never made shorter than this.
  IntColumn get appendFrom => integer().nullable()();

  /// Written straight into the destination, which cannot be continued.
  BoolColumn get inPlace => boolean().withDefault(const Constant(false))();

  /// Why it was skipped or failed.
  TextColumn get note => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {transferId, seq};
}
