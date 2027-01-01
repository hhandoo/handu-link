import 'dart:async';
import 'dart:io';

/// A TCP relay to the test server that can stop passing data either way, as
/// a dead network would, while both sockets stay open.
class FreezableLink {
  FreezableLink._(this._server, this._target);

  final ServerSocket _server;
  final int _target;
  final _sockets = <Socket>[];
  final _serverClosed = Completer<void>();
  bool frozen = false;

  int get port => _server.port;

  /// Completes when the SSH server closes its side.
  Future<void> get serverClosed => _serverClosed.future;

  static Future<FreezableLink> start(int target) async {
    final link = FreezableLink._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), target);
    link._server.listen(link._relay);
    return link;
  }

  Future<void> _relay(Socket client) async {
    final upstream = await Socket.connect(InternetAddress.loopbackIPv4, _target);
    _sockets.addAll([client, upstream]);
    // A relay does not mind a side that went away.
    client.done.ignore();
    upstream.done.ignore();
    client.listen(
      (data) => frozen ? null : upstream.add(data),
      onDone: () => frozen ? null : upstream.close(),
      onError: (Object _) {},
    );
    upstream.listen(
      (data) => frozen ? null : client.add(data),
      onDone: () {
        if (!_serverClosed.isCompleted) _serverClosed.complete();
        client.destroy();
      },
      onError: (Object _) {},
    );
  }

  /// Ends the connections that are open now, as a crashed server would. New
  /// ones still get through.
  void cut() {
    for (final s in _sockets) {
      s.destroy();
    }
    _sockets.clear();
  }

  Future<void> close() async {
    cut();
    await _server.close();
  }
}
