@Tags(['integration'])
@Timeout(Duration(hours: 2))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/domain/entities/entities.dart';

import '../support/test_sshd.dart';
import '../support/transfer_harness.dart';

/// The case resuming exists for, in full size: a very large file whose
/// connection drops at 70%. It needs twice the file's size on disk and many
/// minutes, so it runs only when asked for:
///
///     HANDU_LARGE_FILE_GB=10 flutter test test/integration/transfer_large_file_test.dart
void main() {
  final gb = int.tryParse(Platform.environment['HANDU_LARGE_FILE_GB'] ?? '') ?? 0;
  final skip = !TestSshd.available
      ? 'OpenSSH server binaries not found'
      : gb < 1
      ? 'Set HANDU_LARGE_FILE_GB to run it'
      : null;

  Future<String> sha256Of(String path) async {
    final result = await Process.run('sha256sum', [path]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return (result.stdout as String).split(' ').first;
  }

  for (final up in [false, true]) {
    test('${up ? 'an upload' : 'a download'} that drops at 70% copies only the rest', skip: skip, () async {
      final sshd = await TestSshd.start();
      addTearDown(sshd.dispose);
      final lab = await TransferLab.start(sshd);
      addTearDown(lab.dispose);
      final size = gb * 1000 * 1000 * 1000;
      final source = up ? lab.l('big.bin') : lab.r('big.bin');
      final made = await Process.run('sh', ['-c', 'head -c $size /dev/urandom > "\$0"', source]);
      expect(made.exitCode, 0, reason: '${made.stderr}');

      final conn = await lab.app.connect();
      final at = size ~/ 10 * 7;
      final cut = up ? lab.relay.cutAfter(upBytes: at) : lab.relay.cutAfter(downBytes: at);
      final task = up ? lab.upload('big.bin', conn) : lab.download('big.bin', conn);
      await cut;
      await waitFor(() => task.status == TransferStatus.interrupted);
      final had = (up ? lab.remotePartials : lab.localPartials).single.lengthSync();
      lab.relay.reset();
      await waitFor(
        () => task.isFinished,
        timeout: const Duration(hours: 1),
        describe: () => '${task.status} ${task.phase} ${task.transferredBytes}',
      );
      expect(task.status, TransferStatus.completed, reason: task.error);

      final crossed = up ? lab.relay.up : lab.relay.down;
      // For the record of who runs it: this is what the test is for.
      // ignore: avoid_print
      print('size $size, kept $had, missing ${size - had}, sent after the drop $crossed');
      expect(had, greaterThan(size ~/ 10 * 6));
      expect(crossed, lessThan((size - had) * 1.02 + (4 << 20)));
      expect(await sha256Of(up ? lab.r('big.bin') : lab.l('big.bin')), await sha256Of(source));
    });
  }
}
