import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/core/platform/local_files.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/sftp/transfer_checksum.dart';
import 'package:handu_link/features/sftp/transfer_failure.dart';
import 'package:handu_link/features/sftp/transfer_meter.dart';
import 'package:handu_link/features/sftp/transfer_partial.dart';

/// The parts of the transfer engine that need no server.
void main() {
  group('the meter', () {
    test('follows the last seconds, and leaves waiting out of the time', () {
      var now = Duration.zero;
      final meter = TransferMeter(clock: () => now, before: const Duration(seconds: 7));
      expect(meter.rate, 0);
      meter.start();
      for (var i = 0; i < 100; i++) {
        now += const Duration(milliseconds: 100);
        meter.add(100000);
      }
      expect(meter.rate, closeTo(1000000, 60000));
      for (var i = 0; i < 60; i++) {
        now += const Duration(milliseconds: 100);
        meter.add(20000);
      }
      expect(meter.rate, closeTo(200000, 20000), reason: 'not the average since the start');
      now += const Duration(seconds: 6);
      expect(meter.rate, 0, reason: 'nothing came for longer than it looks back');
      meter.stop();
      now += const Duration(hours: 5);
      expect((meter.rate, meter.active), (0, const Duration(seconds: 29)));
    });

    test('a first burst is not taken for the speed', () {
      var now = Duration.zero;
      final meter = TransferMeter(clock: () => now)..start();
      now += const Duration(milliseconds: 1);
      meter.add(100000);
      expect(meter.rate, 200000);
    });
  });

  group('partial names', () {
    const id = '01234567-89ab-cdef-0123-456789abcdef';
    test('name the transfer and the file, and differ from each other', () {
      expect(TransferPartial.nameFor((id, 3), 'a.iso'), '.a.iso.0123456789ab-3.handulink-part');
      expect(TransferPartial.isPartial(TransferPartial.nameFor((id, 0), 'x')), isTrue);
      expect(TransferPartial.isPartial(TransferPartial.backupNameFor((id, 0), 'x')), isTrue);
      expect(TransferPartial.isPartial('x.part'), isFalse);
    });

    test('fit a file system, without half a character', () {
      for (final name in ['a' * 255, 'ä' * 127, '😀' * 63]) {
        final partial = TransferPartial.nameFor((id, 99999), name);
        expect(utf8.encode(partial).length, lessThanOrEqualTo(255));
        expect(partial, isNot(contains('\uFFFD')));
        expect(utf8.decode(utf8.encode(partial)), partial);
      }
    });
  });

  group('failures', () {
    TransferFailure of(Object e, {bool up = false}) =>
        TransferFailure.from(e, direction: up ? TransferDirection.upload : TransferDirection.download, name: 'a.txt');

    test('are told by kind, in plain words, with what to do', () {
      final cases = <(Object, TransferFailureKind, String)>[
        (SftpStatusError(2, 'No such file'), TransferFailureKind.notFound, 'The server has no a.txt.'),
        (
          SftpStatusError(3, 'Permission denied'),
          TransferFailureKind.permissionDenied,
          'The server refused access to a.txt.',
        ),
        (SftpAbortError('Connection closed'), TransferFailureKind.connectionLost, 'The connection was lost.'),
        (SSHStateError('closed'), TransferFailureKind.connectionLost, 'The connection was lost.'),
        (
          AppException(FailureKind.authentication, 'Wrong password.'),
          TransferFailureKind.authentication,
          'Wrong password.',
        ),
      ];
      for (final (error, kind, message) in cases) {
        final f = of(error);
        expect((f.kind, f.message), (kind, message));
        expect(f.action, isNotEmpty);
      }
    });

    test('a full disk is known on every way of saying it', () {
      for (final code in Platform.isWindows ? [112, 39] : [28, 27]) {
        final f = of(FileSystemException('writeFrom failed', '/x', OSError('full', code)));
        expect((f.kind, f.endsTransfer, f.needsRestart), (TransferFailureKind.noSpace, true, false));
      }
    });

    test('carry no secret', () {
      final f = TransferFailure(TransferFailureKind.unknown, 'x', detail: 'password=hunter2');
      expect(f.detail, isNot(contains('hunter2')));
    });
  });

  group('this computer', () {
    test('reads the free space from df, whatever the names', () {
      expect(
        LocalFileAttributes.parseDf(
          'Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/sda1 1000 400 600 40% /\n',
        ),
        600 * 1024,
      );
      expect(LocalFileAttributes.parseDf('F\n//nas/my share 5 100 50 7 88% /Volumes/my share 9 9 9 9% x\n'), 7 * 1024);
      expect(LocalFileAttributes.parseDf('nonsense'), isNull);
      expect(LocalFileAttributes.parseDf('F\nremote: 0 0 0 0% /mnt/remote\n'), isNull, reason: 'unknown, not full');
    });

    test('tells how much is free, and sets times of folders and modes', () async {
      final dir = await Directory.systemTemp.createTemp('local files ');
      addTearDown(() => dir.delete(recursive: true));
      expect(await LocalFileAttributes.freeSpace(dir.path), greaterThan(0));
      expect(LocalFileAttributes.chmod(dir.path, 0x1E8), isTrue);
      expect(dir.statSync().mode & 0x1FF, 0x1E8);
      expect(LocalFileAttributes.setFolderModified(dir.path, DateTime(2011, 1, 2, 3)), isTrue);
      expect(dir.statSync().modified, DateTime(2011, 1, 2, 3));
      expect(LocalFileAttributes.chmod('${dir.path}/missing', 0x1A4), isFalse);
    }, testOn: 'linux || mac-os');

    test('computes the checksum of a file', () async {
      final dir = await Directory.systemTemp.createTemp('sum');
      addTearDown(() => dir.delete(recursive: true));
      final f = File('${dir.path}/a')..writeAsStringSync('abc');
      expect(await TransferChecksum.local(f.path), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
      expect(TransferChecksum.parse('${'AB' * 32}  -\n'), 'ab' * 32);
      expect(TransferChecksum.parse('sha256sum: no'), isNull);
    });
  });

  test('a server is the same by account, address and key, not by its name', () {
    TransferServer s({String host = 'h', String user = 'u', String? key = 'SHA256:a', String? id}) =>
        TransferServer(connectionId: id, label: 'x', host: host, port: 22, username: user, hostKey: key);
    expect(s(id: '1').isSameServer(s(host: 'H')), isTrue);
    expect(s().isSameServer(s(user: 'root')), isFalse);
    expect(s().isSameServer(s(key: 'SHA256:b')), isFalse, reason: 'another machine at the same address');
    expect(
      s(id: '1').isSameServer(s(id: '2', key: null)),
      isFalse,
      reason: 'nothing proves it',
    );
  });

  group('settings', () {
    test('come back as they were stored', () {
      const s = AppSettings(
        transferMaxDownloads: 3,
        transferMaxUploads: 4,
        transferAutoReconnect: false,
        transferReconnectAttempts: 7,
        transferReconnectDelaySeconds: 9,
        transferAutoResume: false,
        transferResumeAtStart: true,
        transferKeepFailed: false,
        transferVerifyChecksum: true,
        transferPreservePermissions: true,
      );
      final back = AppSettings.fromJson(jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>);
      expect(back.toJson(), s.toJson());
      expect(back.transferMaxUploads, 4);
    });

    test('older ones keep their limit, and nonsense is brought into range', () {
      final old = AppSettings.fromJson({'transferConcurrency': 5});
      expect((old.transferConcurrency, old.transferMaxDownloads, old.transferMaxUploads), (5, 5, 5));
      expect((old.transferAutoReconnect, old.transferResumeAtStart), (true, false));
      final odd = AppSettings.fromJson({
        'transferMaxDownloads': 0,
        'transferMaxUploads': 99,
        'transferReconnectAttempts': -1,
        'transferReconnectDelaySeconds': 100000,
      });
      expect((odd.transferMaxDownloads, odd.transferMaxUploads), (1, 8));
      expect((odd.transferReconnectAttempts, odd.transferReconnectDelaySeconds), (1, 300));
    });
  });
}
