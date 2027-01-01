import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';

import '../ssh/handshake_reader.dart';

/// SOCKS5 reply codes (RFC 1928, section 6).
enum SocksReply {
  succeeded(0),
  generalFailure(1),
  notAllowed(2),
  networkUnreachable(3),
  hostUnreachable(4),
  connectionRefused(5),
  commandNotSupported(7),
  addressTypeNotSupported(8);

  const SocksReply(this.code);
  final int code;

  /// The whole reply. The bound address is the server's, which SSH does not
  /// tell: zeros, as ssh(1) answers.
  List<int> get bytes => [5, code, 0, 1, 0, 0, 0, 0, 0, 0];

  /// Why the SSH server could not open the connection. OpenSSH gives the
  /// system's error text as the description.
  static SocksReply forChannelError(SSHChannelOpenError e) {
    if (e.code == 1) return notAllowed;
    final why = e.description.toLowerCase();
    if (why.contains('refused')) return connectionRefused;
    if (why.contains('network is unreachable')) return networkUnreachable;
    if (why.contains('route') ||
        why.contains('unreachable') ||
        why.contains('timed out') ||
        why.contains('not known') ||
        why.contains('resolution')) {
      return hostUnreachable;
    }
    return e.code == 2 ? connectionRefused : generalFailure;
  }
}

/// Where a SOCKS client asked to go.
typedef SocksDestination = ({String host, int port});

/// A client that did not get as far as a destination. [reply] is what it is
/// told, or null when it does not speak SOCKS5.
class SocksRefusal implements Exception {
  const SocksRefusal(this.reply);
  final List<int>? reply;
}

/// Reads the client's greeting and CONNECT request (RFC 1928), answering
/// the greeting. The reply to the request is the caller's, once it knows
/// whether the destination answers.
///
/// Only CONNECT without a login is offered: the listener is on this
/// computer. A request is never longer than 519 bytes, and each part is
/// read only as far as its own length says.
Future<SocksDestination> readSocksRequest(HandshakeReader reader, Socket socket) async {
  final greeting = await reader.read(2);
  if (greeting[0] != 5) throw const SocksRefusal(null);
  final methods = await reader.read(greeting[1]);
  if (!methods.contains(0)) throw const SocksRefusal([5, 0xff]);
  socket.add(const [5, 0]);

  final request = await reader.read(4);
  if (request[0] != 5) throw const SocksRefusal(null);
  final String host;
  switch (request[3]) {
    case 1:
      host = InternetAddress.fromRawAddress(await reader.read(4)).address;
    case 4:
      host = InternetAddress.fromRawAddress(await reader.read(16)).address;
    case 3:
      final length = (await reader.read(1))[0];
      final name = await reader.read(length);
      host = utf8.decode(name, allowMalformed: true);
      // Anything else is not a name, and must not reach the server's log.
      if (!_name.hasMatch(host)) throw SocksRefusal(SocksReply.generalFailure.bytes);
    default:
      throw SocksRefusal(SocksReply.addressTypeNotSupported.bytes);
  }
  final port = await reader.read(2);
  if (request[1] != 1) throw SocksRefusal(SocksReply.commandNotSupported.bytes);
  return (host: host, port: port[0] << 8 | port[1]);
}

final _name = RegExp(r'^[^\s\x00-\x20\x7f\ufffd]{1,255}$');
