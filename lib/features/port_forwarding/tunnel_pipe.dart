import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// How long a finished tunnel waits for the server to close the channel.
const _closeGrace = Duration(seconds: 30);

/// Copies bytes both ways between [socket] (whose input is [incoming]) and
/// [channel] until both directions have ended, then closes both.
///
/// * A direction that ends closes only that direction: a client that sends
///   its request and shuts down its side still gets the whole answer.
/// * The reader of one side is paused while the other side is full, so a
///   fast sender never fills the memory: at most an SSH window (2 MB) waits.
/// * An error on either side ends the tunnel at once.
Future<void> pipeTunnel({
  required Socket socket,
  required Stream<Uint8List> incoming,
  required SSHForwardChannel channel,
  required void Function(int bytes) onSent,
  required void Function(int bytes) onReceived,
}) async {
  var broken = false;
  void abort() {
    broken = true;
    socket.destroy();
    channel.destroy();
  }

  Future<void> send() async {
    try {
      await channel.sink.addStream(
        // The channel takes an error for data that never came; end it here.
        incoming.handleError((Object _) => abort()).map((data) {
          onSent(data.length);
          return data;
        }),
      );
      await channel.sink.close();
    } on Object {
      abort();
    }
  }

  Future<void> receive() async {
    try {
      await socket.addStream(
        channel.stream.map((data) {
          onReceived(data.length);
          return data;
        }),
      );
      // Everything is with the system now; this tells the client there is no
      // more, and leaves its own sending side open.
      await socket.flush();
      await socket.close();
    } on Object {
      abort();
    }
  }

  socket.done.ignore();
  try {
    await Future.wait([send(), receive()]);
    // The last bytes may still wait for the server's window.
    if (!broken) await channel.done.timeout(_closeGrace, onTimeout: () {});
  } finally {
    channel.destroy();
    socket.destroy();
  }
}
