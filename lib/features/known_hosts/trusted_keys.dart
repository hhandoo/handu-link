import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:uuid/uuid.dart';

import '../../core/errors/app_exception.dart';
import '../../domain/entities/activity_event.dart';
import '../../domain/entities/known_host.dart';
import '../../domain/interfaces/repositories.dart';
import '../../domain/services/known_hosts.dart';
import '../../domain/services/ssh_key_codec.dart';
import '../activity/activity_recorder.dart';

/// Stops [old] entries from vouching for the host [name] once its new key
/// is trusted. An entry for this host alone is deleted. One that also
/// covers other hosts (a list, a wildcard, an imported line) is kept for
/// them, with `!name` added so it no longer matches this host.
Future<void> retireHostKeys(KnownHostRepository repository, List<KnownHost> old, String name) async {
  for (final e in old) {
    if (KnownHostsMatcher.isExactPattern(e.hostPattern, name)) {
      await repository.delete(e.id);
    } else {
      await repository.add(e.copyWith(hostPattern: '${e.hostPattern},!$name'));
    }
  }
}

/// A host's public key, as pasted by the user.
class PastedHostKey {
  const PastedHostKey._(this.keyType, this.publicKeyBase64, this.fingerprint, this._pattern);

  final String keyType;
  final String publicKeyBase64;
  final String fingerprint;

  /// The host field of a known_hosts line; null for a bare public key.
  final String? _pattern;

  /// Host key types this app can check, as known_hosts names them.
  static final Set<String> supportedTypes = {
    for (final t in const SSHAlgorithms().hostkey) KnownHostsMatcher.normalizeKeyType(t.name),
  };

  /// Reads one public key: the content of a server's
  /// `/etc/ssh/ssh_host_*_key.pub`, a known_hosts line, or the output of
  /// `ssh-keyscan`. Throws an [AppException] that says what is wrong.
  factory PastedHostKey.parse(String text) {
    Never fail(String message) => throw AppException(FailureKind.validation, message);

    final lines = const LineSplitter()
        .convert(text)
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !l.startsWith('#'))
        .toList();
    if (lines.isEmpty) fail('Paste the public host key of the server.');
    if (lines.any((l) => l.contains('PRIVATE KEY'))) fail('This is a private key. Paste the public one (.pub).');
    if (lines.length > 1) fail('Paste one key at a time.');
    final fields = lines.single.split(RegExp(r'\s+'));
    if (fields.first.startsWith('@')) fail('Lines with ${fields.first} cannot be added here.');
    final at = fields.length == 1 || fields[1].startsWith('AAAA') ? 0 : 1;
    if (fields.length < at + 2) fail('This is not a public host key. It looks like "ssh-ed25519 AAAA…".');
    final type = fields[at];
    if (!supportedTypes.contains(type)) {
      fail('This is not a host key of a supported type (${supportedTypes.join(', ')}).');
    }
    final Uint8List blob;
    try {
      blob = base64.decode(base64.normalize(fields[at + 1]));
    } on FormatException {
      fail('The key is damaged: it is not valid base64. Copy the whole line.');
    }
    if (!_wellFormed(blob, type)) fail('The key is damaged or cut off. Copy the whole line.');
    return PastedHostKey._(
      type,
      base64.encode(blob),
      SshKeyCodec.fingerprintOfBlob(blob),
      at == 0 ? null : fields.first,
    );
  }

  /// Whether [blob] is a list of length-prefixed fields that ends where it
  /// should and starts with [type]: a cut or altered paste fails here, not
  /// as a "changed key" at the next connection.
  static bool _wellFormed(Uint8List blob, String type) {
    final data = ByteData.sublistView(blob);
    final parts = <Uint8List>[];
    var at = 0;
    while (at < blob.length) {
      if (blob.length - at < 4) return false;
      final length = data.getUint32(at);
      at += 4;
      if (length > blob.length - at) return false;
      parts.add(Uint8List.sublistView(blob, at, at + length));
      at += length;
    }
    if (parts.isEmpty || latin1.decode(parts.first) != type) return false;
    return switch (type) {
      'ssh-ed25519' => parts.length == 2 && parts[1].length == 32,
      _ => parts.length == 3 && parts.skip(1).every((p) => p.isNotEmpty),
    };
  }

  /// Whether the pasted line may stand for this host: it names no host, or
  /// this one.
  bool isFor(String host, int port) => _pattern == null || KnownHostsMatcher.matches(_pattern, host, port);
}

/// Adds, replaces and revokes trusted host keys by hand, for users who got
/// the key from somewhere they trust. Nothing is replaced without naming
/// what it replaces.
class TrustedKeys {
  const TrustedKeys(this._repository, {this.activity});

  final KnownHostRepository _repository;
  final ActivityRecorder? activity;

  /// How [key] compares with what is trusted for the host now. Throws when
  /// it cannot be added: revoked, or trusted already.
  Future<HostKeyCheck> check(String host, int port, PastedHostKey key) async {
    if (!KnownHostsMatcher.isLiteralHost(host)) {
      throw AppException(FailureKind.validation, 'Enter one host name or IP address, without patterns.');
    }
    if (!key.isFor(host, port)) {
      throw AppException(
        FailureKind.validation,
        'The pasted line is for another host than ${KnownHostsMatcher.canonicalName(host, port)}.',
      );
    }
    final check = KnownHostsMatcher.check(await _repository.getAll(), host, port, key.keyType, key.fingerprint);
    if (check.status == HostKeyStatus.revoked) {
      throw AppException(FailureKind.validation, 'This key is marked as revoked and cannot be trusted.');
    }
    if (check.status == HostKeyStatus.trusted) {
      throw AppException(FailureKind.validation, 'This key is already trusted for this host.');
    }
    return check;
  }

  /// Trusts [key] for the host. [replacing] is what the user saw and agreed
  /// to replace: when the list changed since, nothing happens.
  Future<void> trust(String host, int port, PastedHostKey key, {required List<KnownHost> replacing}) async {
    final now = await check(host, port, key);
    final shown = replacing.map((e) => e.id).toSet();
    if (now.conflicting.length != shown.length || !now.conflicting.every((e) => shown.contains(e.id))) {
      throw AppException(FailureKind.validation, 'The trusted keys of this host changed meanwhile. Check them again.');
    }
    final name = KnownHostsMatcher.canonicalName(host, port);
    await retireHostKeys(_repository, now.conflicting, name);
    await _repository.add(
      KnownHost(
        id: const Uuid().v4(),
        hostPattern: name,
        keyType: key.keyType,
        fingerprint: key.fingerprint,
        publicKeyBase64: key.publicKeyBase64,
        createdAt: DateTime.now(),
      ),
    );
    final replaced = replacing.isNotEmpty;
    await _record(
      replaced ? 'host_key_replaced' : 'host_key_trusted',
      replaced ? 'Replaced the trusted host key of $name by hand' : 'Added a trusted host key for $name by hand',
      name,
      key.keyType,
      key.fingerprint,
    );
  }

  /// Refuses the key of [entry] from now on, whichever host presents it.
  Future<void> revoke(KnownHost entry) async {
    await _repository.add(entry.copyWith(revoked: true));
    await _record(
      'host_key_marked_revoked',
      'Marked a host key of ${entry.hostPattern} as revoked',
      entry.hostPattern,
      entry.keyType,
      entry.fingerprint,
    );
  }

  Future<void> _record(String action, String summary, String target, String keyType, String fingerprint) async =>
      activity?.record(
        ActivityCategory.security,
        action,
        outcome: ActivityOutcome.success,
        summary: summary,
        target: target,
        details: {'keyType': keyType, 'fingerprint': fingerprint},
      );
}

/// The host and port of an entry for one plain host, or null for a list, a
/// wildcard or a hashed entry.
({String host, int port})? singleHostOf(KnownHost entry) {
  final bracketed = RegExp(r'^\[([^\[\]]+)\]:(\d{1,5})$').firstMatch(entry.hostPattern.trim());
  final host = bracketed?.group(1) ?? entry.hostPattern.trim();
  if (!KnownHostsMatcher.isLiteralHost(host)) return null;
  return (host: host, port: int.parse(bracketed?.group(2) ?? '22'));
}
