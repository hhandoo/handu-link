@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/domain/entities/entities.dart';
import 'package:handu_link/features/port_forwarding/forward_auto_start.dart';
import 'package:handu_link/features/port_forwarding/forwarding_service.dart';
import 'package:handu_link/features/ssh/ssh_connection.dart';
import 'package:handu_link/features/ssh/ssh_interaction.dart';
import 'package:handu_link/features/ssh/ssh_target.dart';

import '../support/freezable_link.dart';
import '../support/test_env.dart';
import '../support/test_sshd.dart';

/// Port forwarding through a real sshd: every byte crosses the server.
void main() {
  if (!TestSshd.available) {
    test('port forwarding', () {}, skip: 'OpenSSH server binaries not found');
    return;
  }

  late TestSshd sshd;
  late TestEnv env;
  late String keyId;
  late ForwardingService service;
  final servers = <ServerSocket>[];

  /// Ports nothing listens on, for the rules of one test.
  final ports = <int>[];

  setUpAll(() async => sshd = await TestSshd.start());
  tearDownAll(() => sshd.dispose());

  setUp(() async {
    final free = await Future.wait([for (var i = 0; i < 6; i++) ServerSocket.bind('127.0.0.1', 0)]);
    ports.addAll(free.map((s) => s.port));
    await Future.wait(free.map((s) => s.close()));
    env = TestEnv();
    service = ForwardingService();
    final pem = await sshd.createClientKey('fwd_${DateTime.now().microsecondsSinceEpoch}');
    keyId = (await env.vault.importKey(label: 'k', privatePem: pem)).id;
  });
  tearDown(() async {
    await service.stopAll();
    await env.dispose();
    for (final s in servers) {
      await s.close();
    }
    servers.clear();
    ports.clear();
  });

  SshTarget target({String? profileId, int? port}) => SshTarget(
    profileId: profileId,
    label: 'test',
    host: '127.0.0.1',
    port: port ?? sshd.port,
    username: sshd.user,
    authMethod: AuthMethod.publicKey,
    keyId: keyId,
    keepAlive: null,
  );

  Future<SshConnection> connect() async {
    final c = await env.connector.connect(target(), ScriptedInteraction());
    addTearDown(c.close);
    return c;
  }

  Future<ServerSocket> serve(void Function(Socket) onClient, {String host = '127.0.0.1'}) async {
    final server = await ServerSocket.bind(host, 0);
    servers.add(server);
    server.listen(onClient);
    return server;
  }

  Future<ServerSocket> echo({String host = '127.0.0.1'}) => serve(
    (s) => s.listen(s.add, onDone: s.destroy, onError: (Object _) {}),
    host: host,
  );

  PortForwardRule rule(
    ForwardType type, {
    String id = 'r',
    String host = '127.0.0.1',
    int? port,
    int to = 1,
    bool autoStart = false,
  }) => PortForwardRule(
    id: id,
    connectionId: 'c',
    type: type,
    bindHost: host,
    bindPort: port ?? ports.removeLast(),
    targetHost: '127.0.0.1',
    targetPort: to,
    autoStart: autoStart,
    createdAt: DateTime(2026),
  );

  Future<int> start(SshConnection connection, PortForwardRule r) async {
    await service.start(r, connection);
    return r.bindPort;
  }

  group('SOCKS5', () {
    late int port;
    setUp(() async => port = await start(await connect(), rule(ForwardType.dynamic)));

    test('keeps working after more than 128 connections, one after another and at once', () async {
      final server = await echo();
      for (var i = 0; i < 150; i++) {
        final c = await _Socks.connect(port);
        expect(await c.request(_ipv4(server.port)), 0, reason: 'connection $i');
        c.socket.destroy();
      }
      final open = await Future.wait([for (var i = 0; i < 140; i++) _Socks.connect(port)]);
      final replies = await Future.wait([for (final c in open) c.request(_ipv4(server.port))]);
      expect(replies, everyElement(0));
      open.last.socket.add(utf8.encode('still alive'));
      expect(utf8.decode(await open.last.read(11)), 'still alive');
      expect(service.statusOf('r')!.openConnections, greaterThanOrEqualTo(140));
      for (final c in open) {
        c.socket.destroy();
      }
      await _until(() => service.statusOf('r')!.openConnections == 0);
      expect(service.statusOf('r')!.totalConnections, 290);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('takes IPv4, IPv6 and names, and data sent along with the request', () async {
      final server = await echo();
      final byName = [3, 9, ...ascii.encode('localhost'), server.port >> 8, server.port & 0xff];
      final byV6 = <List<int>>[];
      if (await _hasIPv6()) {
        final v6 = await echo(host: '::1');
        byV6.add([4, ...InternetAddress('::1').rawAddress, v6.port >> 8, v6.port & 0xff]);
      }
      for (final destination in [_ipv4(server.port), byName, ...byV6]) {
        final c = await _Socks.connect(port);
        expect(await c.request(destination, then: ascii.encode('early')), 0, reason: '$destination');
        expect(ascii.decode(await c.read(5)), 'early');
        c.socket.destroy();
      }
    });

    test('says why a connection was not made', () async {
      final closed = await ServerSocket.bind('127.0.0.1', 0);
      final closedPort = closed.port;
      await closed.close();
      expect(await (await _Socks.connect(port)).request(_ipv4(closedPort)), 5, reason: 'refused');
      final name = ascii.encode('no-such-host.invalid');
      expect(
        await (await _Socks.connect(port)).request([3, name.length, ...name, 0, 80]),
        isNot(0),
        reason: 'unknown name',
      );
      expect(await (await _Socks.connect(port)).request(_ipv4(1), command: 2), 7, reason: 'BIND');
      expect(await (await _Socks.connect(port)).request([9, 0, 0]), 8, reason: 'address type');
      expect(await (await _Socks.connect(port)).request([3, 3, 97, 10, 98, 0, 80]), 1, reason: 'not a name');
    });

    test('turns away clients that only offer a login, or do not speak SOCKS5', () async {
      final login = await _Socks.open(port);
      login.socket.add([5, 1, 2]);
      expect(await login.read(2), [5, 0xff]);
      expect(await login.read(1), isEmpty, reason: 'closed');
      final http = await _Socks.open(port);
      http.socket.add(ascii.encode('GET / HTTP/1.1\r\n\r\n'));
      expect(await http.read(1), isEmpty, reason: 'closed');
    });

    test('a client that never finishes its request is dropped', () async {
      ForwardingService.handshakeTimeout = const Duration(milliseconds: 300);
      addTearDown(() => ForwardingService.handshakeTimeout = const Duration(seconds: 10));
      final c = await _Socks.open(port);
      c.socket.add([5, 1]);
      expect(await c.read(1), isEmpty);
      await _until(() => service.statusOf('r')!.openConnections == 0);
    });
  });

  // The other side answers only when the client has finished sending.
  for (final type in ForwardType.values) {
    test('${type.name}: the answer still arrives, whole, after the client ends its side', () async {
      final answer = Uint8List(3 * 1024 * 1024);
      for (var i = 0; i < answer.length; i++) {
        answer[i] = i * 31 >> 3;
      }
      final question = List.filled(200 * 1024, 7);
      var asked = 0;
      final server = await serve(
        (s) => s.listen(
          (d) => asked += d.length,
          onDone: () {
            s.add(answer);
            unawaited(s.close());
          },
        ),
      );
      final port = await start(await connect(), rule(type, to: server.port));
      final _Socks client;
      if (type == ForwardType.dynamic) {
        client = await _Socks.connect(port);
        expect(await client.request(_ipv4(server.port)), 0);
      } else {
        client = await _Socks.open(port);
      }
      client.socket.add(question);
      await client.socket.close();
      expect(await client.read(answer.length + 1), answer);
      expect(asked, question.length);
      await _until(() => service.statusOf('r')!.openConnections == 0);
      expect(service.statusOf('r')!.status, ForwardStatus.active);
    });
  }

  test('a big transfer waits for a slow reader instead of filling the memory', () async {
    const total = 96 * 1024 * 1024;
    final chunk = Uint8List(64 * 1024);
    var produced = 0;
    final server = await serve((s) async {
      Stream<List<int>> data() async* {
        while (produced < total) {
          produced += chunk.length;
          yield chunk;
        }
      }

      try {
        await s.addStream(data());
        await s.close();
      } on Object {
        // The test failed and went away.
      }
    });
    final port = await start(await connect(), rule(ForwardType.local, to: server.port));
    // ignore: close_sinks, the forward closes it
    final client = await Socket.connect('127.0.0.1', port);
    var received = 0;
    final done = Completer<void>();
    final sub = client.listen((d) => received += d.length, onDone: done.complete);
    await _until(() => received > 1024 * 1024);
    sub.pause();
    // Everything in between fills up, and then the server has to wait.
    var before = -1;
    while (before != produced) {
      before = produced;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    final waiting = produced - received;
    expect(waiting, lessThan(32 * 1024 * 1024), reason: 'socket buffers and one SSH window, not the whole file');
    expect(service.statusOf('r')!.bytesIn, lessThan(total ~/ 2));
    sub.resume();
    await done.future.timeout(const Duration(minutes: 2));
    expect(received, total);
    expect(service.statusOf('r')!.bytesIn, total);
    await sub.cancel();
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('byte counts are shown while a transfer runs', () async {
    final server = await serve((s) {
      final timer = Timer.periodic(const Duration(milliseconds: 100), (_) => s.add([1]));
      s.listen((_) {}, onDone: timer.cancel, onError: (Object _) => timer.cancel());
    });
    final port = await start(await connect(), rule(ForwardType.local, to: server.port));
    final client = await _Socks.open(port);
    await client.read(1);
    var shown = 0;
    service.addListener(() => shown = service.statusOf('r')?.bytesIn ?? shown);
    unawaited(client.read(1000).then((_) {}, onError: (Object _) {}));
    await _until(() => shown > 1);
    client.socket.destroy();
  });

  test('a big upload waits for a slow server, and arrives whole', () async {
    const total = 64 * 1024 * 1024;
    final gate = Completer<void>();
    var received = 0;
    final done = Completer<void>();
    final server = await serve((s) async {
      await gate.future;
      s.listen((d) => received += d.length, onDone: done.complete);
    });
    final port = await start(await connect(), rule(ForwardType.local, to: server.port));
    final client = await Socket.connect('127.0.0.1', port);
    client.listen((_) {});
    final chunk = Uint8List(64 * 1024);
    final sending = client.addStream(Stream.fromIterable([for (var i = 0; i < total ~/ chunk.length; i++) chunk]));
    var before = -1;
    while (before != service.statusOf('r')!.bytesOut) {
      before = service.statusOf('r')!.bytesOut;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    expect(before, lessThan(24 * 1024 * 1024), reason: 'read from the client no faster than the server takes it');
    gate.complete();
    await sending;
    await client.close();
    await done.future.timeout(const Duration(minutes: 2));
    expect(received, total);
  }, timeout: const Timeout(Duration(minutes: 3)));

  for (final type in ForwardType.values) {
    test('${type.name}: stopping ends open connections and frees the port', () async {
      final server = await echo();
      final port = await start(await connect(), rule(type, to: server.port));
      final client = type == ForwardType.dynamic ? await _Socks.connect(port) : await _Socks.open(port);
      if (type == ForwardType.dynamic) await client.request(_ipv4(server.port));
      client.socket.add([1]);
      expect(await client.read(1), [1]);
      await service.stop('r');
      expect(service.statusOf('r'), isNull);
      expect(await client.read(1).onError<SocketException>((_, _) => []), isEmpty, reason: 'cut off');
      await expectLater(Socket.connect('127.0.0.1', port), throwsA(isA<SocketException>()));
    });

    test('${type.name}: stopped while it is starting, it does not come up afterwards', () async {
      final connection = await connect();
      connection.retain();
      final port = ports.removeLast();
      final starting = service.start(rule(type, port: port, to: 9), connection);
      await service.stop('r');
      await starting;
      expect(service.isRunning('r'), isFalse);
      await expectLater(Socket.connect('127.0.0.1', port), throwsA(isA<SocketException>()));
      expect(connection.users, 1, reason: 'released once');
    });
  }

  test('remote: a target that is not there closes the connection on the server', () async {
    final port = await start(await connect(), rule(ForwardType.remote, to: 1));
    final client = await _Socks.open(port);
    expect(await client.read(1), isEmpty);
    await _until(() => service.statusOf('r')!.openConnections == 0);
  });

  test('one port on two addresses is no conflict; on every address it is', () async {
    final connection = await connect();
    final port = await start(connection, rule(ForwardType.dynamic));
    await service.start(rule(ForwardType.dynamic, id: 'other', host: '127.0.0.2', port: port), connection);
    expect(service.isRunning('other'), isTrue);
    for (final host in ['0.0.0.0', '*', 'localhost']) {
      await expectLater(
        service.start(rule(ForwardType.dynamic, id: 'all', host: host, port: port), connection),
        throwsA(isA<AppException>().having((e) => e.kind, 'kind', FailureKind.portInUse)),
      );
      expect(service.statusOf('all')!.status, ForwardStatus.failed, reason: 'the page shows why');
    }
  });

  test('a closed connection does not start a forward', () async {
    final connection = await connect();
    unawaited(connection.close());
    await expectLater(
      service.start(rule(ForwardType.dynamic), connection),
      throwsA(isA<AppException>().having((e) => e.kind, 'kind', FailureKind.disconnected)),
    );
  });

  group('automatic start', () {
    late ForwardAutoStarter starter;
    late FreezableLink link;
    late StreamSubscription<Object?> sub;

    setUp(() async {
      link = await FreezableLink.start(sshd.port);
      final now = DateTime.now();
      await env.connections.upsert(
        ConnectionProfile(
          id: 'c',
          name: 'c',
          host: '127.0.0.1',
          port: link.port,
          username: sshd.user,
          createdAt: now,
          updatedAt: now,
        ),
      );
      starter = ForwardAutoStarter(
        rules: env.forwards.getAll,
        service: () => service,
        openedForTerminal: env.manager.openedForTerminal,
      );
      sub = env.manager.changes.listen(starter.update);
    });
    tearDown(() async {
      await sub.cancel();
      await link.close();
    });

    test('marked rules start with a terminal, not with the app\'s own connection', () async {
      await env.forwards.upsert(rule(ForwardType.dynamic, id: 'auto', autoStart: true));
      await env.forwards.upsert(rule(ForwardType.dynamic, id: 'manual'));
      final t = target(profileId: 'c', port: link.port);
      final pooled = await env.manager.shared(t, ScriptedInteraction());
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(service.isRunning('auto'), isFalse);
      await env.manager.connect(t, ScriptedInteraction());
      await _until(() => service.isRunning('auto'));
      expect(service.isRunning('manual'), isFalse);
      await pooled.close();
    });

    test('a forward lost with its connection returns with the next one, unless it was stopped', () async {
      await env.forwards.upsert(rule(ForwardType.dynamic, id: 'a'));
      await env.forwards.upsert(rule(ForwardType.dynamic, id: 'b'));
      final t = target(profileId: 'c', port: link.port);
      final first = await env.manager.connect(t, ScriptedInteraction());
      await service.start(rule(ForwardType.dynamic, id: 'a'), first);
      await service.start(rule(ForwardType.dynamic, id: 'b'), first);
      link.cut();
      await first.closed;
      await _until(() => service.wasLost('a') && service.wasLost('b'));
      expect(service.statusOf('a')!.status, ForwardStatus.failed);
      await service.stop('b');
      await env.manager.connect(t, ScriptedInteraction());
      await _until(() => service.isRunning('a'));
      expect(service.isRunning('b'), isFalse);
    });

    test('one that could not come back with the next connection tries again with the one after', () async {
      final r = rule(ForwardType.remote, id: 'a');
      await env.forwards.upsert(r);
      final t = target(profileId: 'c', port: link.port);
      final first = await env.manager.connect(t, ScriptedInteraction());
      await service.start(r, first);
      link.cut();
      await first.closed;
      await _until(() => service.wasLost('a'));
      // The server frees the port when it notices; something else has it then.
      late ServerSocket taken;
      for (var i = 0; ; i++) {
        try {
          taken = await ServerSocket.bind('127.0.0.1', r.bindPort);
          break;
        } on SocketException {
          if (i > 100) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      final second = await env.manager.connect(t, ScriptedInteraction());
      await _until(() => service.statusOf('a')!.error?.contains('refused to listen') ?? false);
      expect(service.wasLost('a'), isTrue);
      await taken.close();
      await second.close();
      await env.manager.connect(t, ScriptedInteraction());
      await _until(() => service.isRunning('a') && !service.wasLost('a'));
    });

    test('a forward whose connection the user closed stays stopped', () async {
      await env.forwards.upsert(rule(ForwardType.dynamic, id: 'a'));
      final t = target(profileId: 'c', port: link.port);
      final first = await env.manager.connect(t, ScriptedInteraction());
      await service.start(rule(ForwardType.dynamic, id: 'a'), first);
      await first.close();
      await _until(() => !service.isRunning('a'));
      await env.manager.connect(t, ScriptedInteraction());
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(service.isRunning('a'), isFalse);
    });
  });

  test('a server whose host key changed gets no forward', () async {
    final own = await TestSshd.start();
    addTearDown(own.dispose);
    final pem = await own.createClientKey('changed');
    final key = await env.vault.importKey(label: 'own', privatePem: pem);
    final t = SshTarget(
      label: 'own',
      host: '127.0.0.1',
      port: own.port,
      username: own.user,
      authMethod: AuthMethod.publicKey,
      keyId: key.id,
    );
    await (await env.manager.shared(t, ScriptedInteraction())).close();
    await own.rotateHostKey();
    final ui = ScriptedInteraction(hostKey: HostKeyDecision.reject);
    await expectLater(
      env.manager.shared(t, ui),
      throwsA(isA<AppException>().having((e) => e.kind, 'kind', FailureKind.hostKeyChanged)),
    );
    expect(ui.hostKeyRequests, hasLength(1));
  });
}

List<int> _ipv4(int port) => [1, 127, 0, 0, 1, port >> 8, port & 0xff];

Future<bool> _hasIPv6() async {
  try {
    await (await ServerSocket.bind('::1', 0)).close();
    return true;
  } on SocketException {
    return false;
  }
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) throw TimeoutException('condition not met');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

/// A client of the forward, reading exact amounts.
class _Socks {
  _Socks(this.socket) : _in = StreamIterator(socket);
  final Socket socket;
  final StreamIterator<Uint8List> _in;
  var _left = <int>[];

  static Future<_Socks> open(int port) async => _Socks(await Socket.connect('127.0.0.1', port));

  static Future<_Socks> connect(int port) async {
    final c = await open(port);
    c.socket.add([5, 1, 0]);
    expect(await c.read(2), [5, 0]);
    return c;
  }

  /// The reply code.
  Future<int> request(List<int> destination, {int command = 1, List<int> then = const []}) async {
    socket.add([5, command, 0, ...destination, ...then]);
    final reply = await read(10);
    expect(reply, hasLength(10));
    expect(reply[0], 5);
    return reply[1];
  }

  /// [n] bytes, or fewer when the other side ends first.
  Future<List<int>> read(int n) async {
    final out = BytesBuilder()..add(_left);
    while (out.length < n && await _in.moveNext().timeout(const Duration(seconds: 30))) {
      out.add(_in.current);
    }
    final all = out.takeBytes();
    _left = all.length > n ? all.sublist(n) : [];
    return all.length > n ? all.sublist(0, n) : all;
  }
}
