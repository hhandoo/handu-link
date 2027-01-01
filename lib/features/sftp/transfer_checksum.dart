import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';

import '../../core/errors/app_exception.dart';
import '../../core/security/shell.dart';
import '../remote/ssh_command_runner.dart';
import '../ssh/ssh_connection.dart';

/// SHA-256 of files on both sides, to prove that a copy is its source.
abstract final class TransferChecksum {
  /// The checksum of a file on this computer, in hex. Computed in an isolate
  /// of its own, reading a piece at a time.
  static Future<String> local(String path) => Isolate.run(() {
    final digest = SHA256Digest();
    final file = File(path).openSync();
    try {
      while (true) {
        final chunk = file.readSync(1 << 20);
        if (chunk.isEmpty) break;
        digest.update(chunk, 0, chunk.length);
      }
    } finally {
      file.closeSync();
    }
    final out = Uint8List(digest.digestSize);
    digest.doFinal(out, 0);
    return out.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  });

  /// The checksum the server computes for [path], or null when it has no
  /// tool for it, the user may not run commands, or it took longer than
  /// [timeout]. The path goes to the tool as its input, so no name can be
  /// taken for an option.
  static Future<String?> remote(SshConnection connection, String path, {required Duration timeout}) async {
    final file = shellQuote(path);
    final script =
        'if command -v sha256sum >/dev/null 2>&1; then sha256sum < $file; '
        'elif command -v shasum >/dev/null 2>&1; then shasum -a 256 < $file; '
        'elif command -v sha256 >/dev/null 2>&1; then sha256 -q < $file; '
        'elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 -r < $file; '
        'else exit 127; fi';
    try {
      final r = await SshCommandRunner(connection).run(script, timeout: timeout, maxOutputBytes: 4096);
      return r.exitCode == 0 ? parse(r.stdout) : null;
    } on AppException {
      return null;
    }
  }

  /// The checksum at the start of a tool's output.
  static String? parse(String out) =>
      RegExp(r'^([0-9a-fA-F]{64})(\s|$)').firstMatch(out.trimLeft())?.group(1)?.toLowerCase();
}
