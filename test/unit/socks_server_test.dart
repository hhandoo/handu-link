import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/port_forwarding/forwarding_service.dart';
import 'package:handu_link/features/port_forwarding/socks_server.dart';
import 'package:handu_link/features/ssh/handshake_reader.dart';

void main() {
  /// What the server makes of [request], sent after the greeting.
  Future<SocksDestination> read(List<int> request) async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    final client = await Socket.connect('127.0.0.1', server.port);
    final accepted = await server.first;
    addTearDown(() {
      client.destroy();
      accepted.destroy();
    });
    client.add([5, 1, 0]);
    // One byte at a time, as a slow line may deliver it.
    for (final b in request) {
      client.add([b]);
    }
    return readSocksRequest(
      HandshakeReader(accepted, peer: 'The SOCKS client'),
      accepted,
    ).timeout(const Duration(seconds: 5));
  }

  test('reads IPv4, IPv6 and name destinations', () async {
    expect(await read([5, 1, 0, 1, 10, 0, 0, 7, 0x1f, 0x90]), (host: '10.0.0.7', port: 8080));
    final v6 = InternetAddress('2001:db8::7').rawAddress;
    expect(await read([5, 1, 0, 4, ...v6, 0, 22]), (host: '2001:db8::7', port: 22));
    final name = ascii.encode('db.internal');
    expect(await read([5, 1, 0, 3, name.length, ...name, 1, 0xbb]), (host: 'db.internal', port: 443));
  });

  test('refuses an empty name and one with control characters', () async {
    for (final name in ['', 'a\nb', 'a b']) {
      await expectLater(
        read([5, 1, 0, 3, name.length, ...ascii.encode(name), 0, 80]),
        throwsA(isA<SocksRefusal>().having((r) => r.reply![1], 'reply', 1)),
      );
    }
  });

  test('the reply says why the server could not connect', () {
    SocksReply reply(int code, String why) => SocksReply.forChannelError(SSHChannelOpenError(code, why));
    expect(reply(1, 'open failed'), SocksReply.notAllowed);
    expect(reply(2, 'Connection refused'), SocksReply.connectionRefused);
    expect(reply(2, 'Network is unreachable'), SocksReply.networkUnreachable);
    expect(reply(2, 'No route to host'), SocksReply.hostUnreachable);
    expect(reply(2, 'Connection timed out'), SocksReply.hostUnreachable);
    expect(reply(2, 'Name or service not known'), SocksReply.hostUnreachable);
    expect(reply(4, 'resource shortage'), SocksReply.generalFailure);
  });

  test('two rules clash on the same address or when one takes every address', () {
    PortForwardRule rule(String host, {ForwardType type = ForwardType.local, int port = 80}) => PortForwardRule(
      id: '$host$type$port',
      connectionId: 'c',
      type: type,
      bindHost: host,
      bindPort: port,
      createdAt: DateTime(2026),
    );
    bool clash(String a, String b) => ForwardingService.sameListener(rule(a), rule(b));
    expect(clash('127.0.0.1', 'localhost'), isTrue);
    expect(clash('[::1]', '::1'), isTrue);
    expect(clash('0.0.0.0', '192.168.1.4'), isTrue);
    expect(clash('127.0.0.1', '*'), isTrue);
    expect(clash('127.0.0.1', '127.0.0.2'), isFalse);
    expect(ForwardingService.sameListener(rule('127.0.0.1'), rule('127.0.0.1', port: 81)), isFalse);
    expect(ForwardingService.sameListener(rule('127.0.0.1'), rule('127.0.0.1', type: ForwardType.remote)), isFalse);
  });
}
