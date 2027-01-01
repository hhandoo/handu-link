import 'dart:async';
import 'dart:io';

/// A TCP relay in front of a test server whose connections can be cut like a
/// cable, after a chosen number of bytes too, and which counts what crosses.
class CuttableRelay {
  CuttableRelay._(this._server, this._targetPort) {
    _server.listen(_accept);
  }

  static Future<CuttableRelay> start(int targetPort) async =>
      CuttableRelay._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), targetPort);

  final ServerSocket _server;
  final int _targetPort;
  final _links = <(Socket, Socket)>{};

  int get port => _server.port;

  /// Bytes from the server to the client, and back, since the last [reset].
  int down = 0;
  int up = 0;

  /// Connections accepted.
  int accepted = 0;

  /// Drops new connections at once, as if the server were unreachable.
  bool refuse = false;

  /// Swallows everything in both directions without closing: a network that
  /// went away without a word.
  bool frozen = false;

  int? _cutDown;
  int? _cutUp;
  Completer<void>? _wasCut;

  void reset() => down = up = 0;

  /// Cuts everything once [downBytes] more came from the server, or
  /// [upBytes] more went to it. Completes when that has happened; with
  /// [thenRefuse], nothing gets through afterwards.
  Future<void> cutAfter({int? downBytes, int? upBytes, bool thenRefuse = false}) {
    _cutDown = downBytes == null ? null : down + downBytes;
    _cutUp = upBytes == null ? null : up + upBytes;
    final done = _wasCut = Completer<void>();
    return done.future.then((_) => refuse = refuse || thenRefuse);
  }

  /// Ends every open connection without a farewell.
  void cut() {
    _cutDown = _cutUp = null;
    for (final (a, b) in _links.toList()) {
      a.destroy();
      b.destroy();
    }
    _links.clear();
    final done = _wasCut;
    _wasCut = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  Future<void> _accept(Socket client) async {
    accepted++;
    if (refuse) return client.destroy();
    final Socket upstream;
    try {
      upstream = await Socket.connect(InternetAddress.loopbackIPv4, _targetPort);
    } on SocketException {
      return client.destroy();
    }
    if (refuse) {
      upstream.destroy();
      return client.destroy();
    }
    final link = (client, upstream);
    _links.add(link);
    for (final s in [client, upstream]) {
      s.setOption(SocketOption.tcpNoDelay, true);
      s.done.catchError((Object _) {}).ignore();
    }
    void end() {
      _links.remove(link);
      client.destroy();
      upstream.destroy();
    }

    // Forwarded with the pace of the receiving side, so that a cut leaves
    // little on the way.
    Future<void> pipe(Socket from, Socket to, bool Function(int bytes) count) async {
      try {
        await for (final chunk in from) {
          if (frozen) continue;
          if (count(chunk.length)) return cut();
          to.add(chunk);
          await to.flush();
        }
      } on Object {
        // Cut.
      }
      end();
    }

    unawaited(
      pipe(upstream, client, (n) {
        down += n;
        return _cutDown != null && down >= _cutDown!;
      }),
    );
    unawaited(
      pipe(client, upstream, (n) {
        up += n;
        return _cutUp != null && up >= _cutUp!;
      }),
    );
  }

  Future<void> close() async {
    refuse = true;
    cut();
    await _server.close();
  }
}
