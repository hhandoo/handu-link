import 'dart:io';

import 'package:dartssh2/dartssh2.dart' show SSHSocketError;
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';

void main() {
  test('a connection that breaks is told in plain words, not in those of the system', () {
    for (final said in ['Broken pipe', 'Connection reset by peer', 'Software caused connection abort']) {
      final e = AppException.from(SSHSocketError(SocketException('Write failed', osError: OSError(said, 32))));
      expect(e.message, 'The network or the other side cut the connection.');
      expect(e.kind, FailureKind.network);
      expect(e.isRetryable, isTrue);
      expect('${e.cause}', contains(said), reason: 'the log keeps the detail');
    }
    expect(
      AppException.from(const SocketException('Broken pipe'), action: 'Connecting').message,
      'Connecting: the network or the other side cut the connection.',
    );
    // Others say what is wrong already.
    expect(
      AppException.from(const SocketException('', osError: OSError('Connection refused', 111))).message,
      'Connection refused',
    );
  });
}
