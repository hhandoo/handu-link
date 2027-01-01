import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/features/ssh/keep_alive.dart';

void main() {
  test('a server that hangs up at once leaves no unhandled error', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((client) => client.destroy());
    final stray = <Object>[];
    for (var i = 0; i < 50; i++) {
      await runZonedGuarded(() async {
        final socket = await SSHSocket.connect('127.0.0.1', server.port);
        // Gives the hang-up time to arrive before the greeting is sent.
        await Future<void>.delayed(const Duration(milliseconds: 1));
        final client = SSHClient(CountingSocket(socket), username: 'x', onVerifyHostKey: (_, _) => false);
        await expectLater(client.authenticated, throwsA(isA<Object>()));
      }, (error, _) => stray.add(error));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(stray, isEmpty);
  });
}
