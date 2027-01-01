import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/platform/platform_info.dart';
import 'package:handu_link/features/sftp/transfer_notices.dart';
import 'package:handu_link/features/sftp/transfer_overview.dart';
import 'package:handu_link/features/sftp/transfer_queue.dart';
import 'package:handu_link/features/sftp/ui/open_local.dart';

import '../support/fake_transfers.dart';

TransferTask _lost({TransferPhase phase = TransferPhase.waitingToReconnect, String server = 'web-1'}) => fakeTransfer(
  'big.iso',
  TransferStatus.interrupted,
  megabytes: 10240,
  doneMegabytes: 6656,
  phase: phase,
  server: server,
  failure: TransferFailure(TransferFailureKind.connectionLost, 'The connection was lost.'),
);

void main() {
  group('what is said about a transfer', () {
    final now = DateTime(2026, 1, 2, 12);

    test('a lost connection says where it stopped, when it tries again and how often it has', () {
      final t = _lost()
        ..retryAt = now.add(const Duration(milliseconds: 4200))
        ..reconnectAttempt = 2
        ..reconnectAttempts = 8;
      expect(t.statusText(now: now), 'Connection lost at 6.5 GB of 10.0 GB. Reconnecting in 5s (try 2 of 8).');
      t.phase = TransferPhase.authenticating;
      expect(t.statusText(now: now), 'Connection lost at 6.5 GB of 10.0 GB. Signing in (try 2 of 8).');
      t.phase = TransferPhase.restoringSftp;
      expect(t.statusText(now: now), contains('Opening the file session'));
      t.phase = TransferPhase.none;
      expect(t.statusText(now: now), 'Connection lost at 6.5 GB of 10.0 GB.');
    });

    test('nothing that is not moving gives a time left', () {
      for (final status in TransferStatus.values.where((s) => s != TransferStatus.running)) {
        final t = fakeTransfer('a', status, megabytes: 100, doneMegabytes: 50, rate: 10);
        expect(t.remainingText, isNull, reason: status.name);
        expect(TransferOverview([t]).remaining, isNull, reason: status.name);
      }
      final checking = fakeTransfer(
        'a',
        TransferStatus.running,
        megabytes: 100,
        doneMegabytes: 50,
        rate: 10,
        phase: TransferPhase.validating,
      );
      expect(checking.remainingText, isNull);
      expect(checking.statusText(), 'Checking what has arrived already');
    });

    test('every state has a line of its own', () {
      final running = fakeTransfer(
        'a',
        TransferStatus.running,
        megabytes: 100,
        doneMegabytes: 50,
        rate: 10,
        phase: TransferPhase.transferring,
      );
      expect(running.statusText(), 'Uploading, 50.0 MB of 100 MB');
      expect(running.remainingText, '5s left');
      expect(fakeTransfer('a', TransferStatus.queued, megabytes: 5).statusText(), 'Waiting, 5.0 MB');
      expect(
        fakeTransfer('a', TransferStatus.paused, megabytes: 100, doneMegabytes: 50).statusText(),
        'Paused at 50.0 MB of 100 MB',
      );
      expect(fakeTransfer('a', TransferStatus.completed, megabytes: 5).statusText(), 'Completed, 5.0 MB');
      expect(
        fakeTransfer(
          'a',
          TransferStatus.failed,
          megabytes: 100,
          doneMegabytes: 50,
          failure: TransferFailure(TransferFailureKind.noSpace, 'The disk is full'),
        ).statusText(),
        'The disk is full. 50.0 MB kept.',
      );
      expect(
        fakeTransfer('a', TransferStatus.cancelled, megabytes: 100, doneMegabytes: 50).statusText(),
        'Cancelled at 50.0 MB of 100 MB, partial copy kept',
      );
      expect(fakeTransfer('a', TransferStatus.cancelled, megabytes: 100).statusText(), 'Cancelled');
    });

    test('of a folder only unfinished files count as partial', () {
      final t = fakeTransfer('dir', TransferStatus.paused, folder: true, megabytes: 100, doneMegabytes: 60)
        ..files = [
          TransferFile(seq: 0, path: 'a', size: 50, transferred: 50, status: TransferFileStatus.done),
          TransferFile(seq: 1, path: 'b', size: 50, transferred: 10, status: TransferFileStatus.active),
        ];
      expect(t.partialBytes, 10);
    });
  });

  test('the overview adds up what runs and what waits for the user', () {
    final o = TransferOverview([
      fakeTransfer(
        'a',
        TransferStatus.running,
        megabytes: 100,
        doneMegabytes: 40,
        rate: 10,
        phase: TransferPhase.transferring,
      ),
      fakeTransfer(
        'b',
        TransferStatus.running,
        megabytes: 100,
        doneMegabytes: 60,
        rate: 10,
        phase: TransferPhase.transferring,
      ),
      fakeTransfer('c', TransferStatus.queued, megabytes: 100),
      _lost(),
      _lost(phase: TransferPhase.needsAttention),
      fakeTransfer('d', TransferStatus.failed),
    ]);
    expect(o.headline, '2 running, 1 waiting, 1 reconnecting, 1 interrupted');
    expect(o.attentionText, '1 needs you');
    expect(o.rate, 20 * 1024 * 1024);
    expect(o.remaining, const Duration(seconds: 5), reason: '100 MB left of the two that run');
    expect(o.unfinished, 5);
    expect(TransferOverview([fakeTransfer('d', TransferStatus.failed)]).headline, '1 failed');
  });

  group('notices', () {
    var busy = false;

    /// With the clock of the test, which only [WidgetTester.pump] moves.
    void run(String name, Future<void> Function(WidgetTester tester, TransferNotices n, List<String> said) body) =>
        testWidgets(name, (tester) async {
          busy = false;
          final said = <String>[];
          final n = TransferNotices(
            show: (notice) => said.add('$notice'),
            isBusy: () => busy,
            clock: tester.binding.clock.now,
          );
          await body(tester, n, said);
          n.dispose();
        });

    run('many completions at once are one message', (tester, n, said) async {
      for (var i = 0; i < 40; i++) {
        n.add(TransferEvent(TransferEventKind.completed, fakeTransfer('f$i', TransferStatus.completed)));
      }
      await tester.pump(const Duration(seconds: 2));
      expect(said, ['40 uploads completed.']);
    });

    run('small files that follow each other are told of when the last is done, a long one at once', (
      tester,
      n,
      said,
    ) async {
      busy = true;
      n.add(TransferEvent(TransferEventKind.completed, fakeTransfer('small', TransferStatus.completed)));
      n.add(
        TransferEvent(
          TransferEventKind.completed,
          fakeTransfer('big.iso', TransferStatus.completed, upload: false, active: const Duration(minutes: 3)),
        ),
      );
      await tester.pump(const Duration(seconds: 5));
      expect(said, ['Downloaded big.iso from web-1.']);
      busy = false;
      await tester.pump(const Duration(seconds: 5));
      expect(said.last, 'Uploaded small to web-1.');
      expect(said, hasLength(2));
    });

    run('a connection lost over and over is mentioned once in a while, for all its transfers', (tester, n, said) async {
      for (var round = 0; round < 5; round++) {
        for (var i = 0; i < 3; i++) {
          n.add(TransferEvent(TransferEventKind.connectionLost, _lost()));
        }
        await tester.pump(const Duration(seconds: 5));
        n.add(TransferEvent(TransferEventKind.connectionRestored, _lost()));
        await tester.pump(const Duration(seconds: 5));
      }
      expect(said, [
        'The connection to web-1 was lost. What has arrived is kept. '
            'Transfers continue by themselves once it is back.',
        'Connected to web-1 again. Transfers continue.',
      ]);
      await tester.pump(const Duration(minutes: 3));
      n.add(TransferEvent(TransferEventKind.connectionLost, _lost()));
      await tester.pump(const Duration(seconds: 2));
      expect(said, hasLength(3));
    });

    run('a connection that is back at once is not worth a message', (tester, n, said) async {
      n.add(TransferEvent(TransferEventKind.connectionLost, _lost()));
      await tester.pump(const Duration(milliseconds: 300));
      n.add(TransferEvent(TransferEventKind.connectionRestored, _lost()));
      await tester.pump(const Duration(seconds: 5));
      expect(said, isEmpty);
    });

    run('a failure says why, and lack of space is not told twice', (tester, n, said) async {
      final t = fakeTransfer(
        'a.zip',
        TransferStatus.failed,
        failure: TransferFailure(TransferFailureKind.noSpace, 'The disk is full.', action: 'Make room, then retry.'),
      );
      n
        ..add(TransferEvent(TransferEventKind.failed, t))
        ..add(TransferEvent(TransferEventKind.noSpace, t));
      await tester.pump(const Duration(seconds: 5));
      expect(said, ['Upload of a.zip failed: The disk is full. Make room, then retry.']);
    });

    run('what was decided meanwhile is not asked for', (tester, n, said) async {
      final t = _lost(phase: TransferPhase.needsAttention);
      n.add(TransferEvent(TransferEventKind.needsAttention, t));
      t
        ..status = TransferStatus.running
        ..phase = TransferPhase.transferring;
      await tester.pump(const Duration(seconds: 5));
      expect(said, isEmpty);
    });
  });

  test('a file that would run is told from one that opens, whatever its name pretends', () {
    for (final name in [
      '/d/report.pdf.exe',
      '/d/a.BAT',
      '/d/x.desktop',
      '/d/run.command',
      '/d/a.ps1',
      '/d/i.msi',
      '/d/setup.py',
    ]) {
      expect(opensAsProgram(name), isTrue, reason: name);
    }
    for (final name in ['/d/report.pdf', '/d/exe', '/d/photo.jpg', '/d/a.exe.txt']) {
      expect(opensAsProgram(name), isFalse, reason: name);
    }
    expect(opensAsProgram('/d/install', mode: 0x1ED), isTrue, reason: 'macOS runs it in a terminal');
    expect(opensAsProgram('/d/install', mode: 0x1A4), isFalse);
    expect(opensAsProgram('/d/photo.jpg', mode: 0x1FF), isFalse);
    PlatformInfo.debugIsMacOS = true;
    addTearDown(() => PlatformInfo.debugIsMacOS = null);
    expect(opensAsProgram('/d/Photos.app', folder: true), isTrue);
    expect(opensAsProgram('/d/photos', folder: true, mode: 0x1ED), isFalse, reason: 'every folder has these bits');
  });
}
