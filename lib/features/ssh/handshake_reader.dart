import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import '../../core/errors/app_exception.dart';

/// Reads a short binary or HTTP handshake from a socket, then hands the
/// socket on with whatever came after the handshake. Used towards a proxy
/// and by the app's own SOCKS5 server.
///
/// Reading stops once [maxBuffered] bytes wait unread, so a peer that
/// floods the handshake cannot fill the memory.
class HandshakeReader {
  /// [peer] starts the error messages ("The proxy closed the connection.").
  HandshakeReader(this._socket, {required this._peer, this.maxBuffered = 64 * 1024}) {
    _sub = _socket.listen(
      (chunk) {
        _buffer.add(chunk);
        _wake();
        if (_buffer.length >= maxBuffered && !_paused) {
          _paused = true;
          _sub.pause();
        }
      },
      onError: (Object e) {
        _error = e;
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
    );
  }

  final Socket _socket;
  final String _peer;
  final int maxBuffered;
  late final StreamSubscription<Uint8List> _sub;
  final _buffer = BytesBuilder();
  Completer<void>? _waiting;
  bool _paused = false;
  bool _done = false;
  Object? _error;

  void _wake() {
    final w = _waiting;
    _waiting = null;
    w?.complete();
  }

  Future<void> _more() async {
    if (_error != null) throw AppException(FailureKind.network, '$_peer connection failed.', cause: _error);
    if (_done) throw AppException(FailureKind.network, '$_peer closed the connection.');
    final waiting = _waiting = Completer<void>();
    if (_paused) {
      _paused = false;
      _sub.resume();
    }
    await waiting.future;
  }

  Future<Uint8List> read(int n) async {
    while (_buffer.length < n) {
      await _more();
    }
    final all = _buffer.takeBytes();
    _buffer.add(Uint8List.sublistView(all, n));
    return Uint8List.sublistView(all, 0, n);
  }

  /// The header up to and including the blank line; null when it grows
  /// past [max] bytes.
  Future<String?> readHeader(int max) async {
    var scanned = 0;
    while (true) {
      final bytes = _buffer.toBytes();
      for (var i = scanned < 3 ? 3 : scanned; i < bytes.length && i < max; i++) {
        if (bytes[i - 3] == 13 && bytes[i - 2] == 10 && bytes[i - 1] == 13 && bytes[i] == 10) {
          return latin1.decode(await read(i + 1));
        }
      }
      if (bytes.length >= max) return null;
      scanned = bytes.length;
      await _more();
    }
  }

  void cancel() => unawaited(_sub.cancel());

  SSHSocket handOver() {
    if (!_paused) _sub.pause();
    final leftover = _buffer.takeBytes();
    return _HandedOverSocket(_socket, _sub, leftover, done: _done, error: _error);
  }
}

/// The socket once the handshake is over: bytes that arrived with it come
/// first, and pausing the stream pauses reading from the network
/// (back-pressure).
class _HandedOverSocket implements SSHSocket {
  _HandedOverSocket(
    this._socket,
    StreamSubscription<Uint8List> sub,
    Uint8List leftover, {
    bool done = false,
    Object? error,
  }) : _sub = sub {
    _controller = StreamController<Uint8List>(
      onListen: () {
        if (leftover.isNotEmpty) _controller.add(leftover);
        if (error != null) _controller.addError(error);
        if (done) {
          unawaited(_controller.close());
          return;
        }
        _sub
          ..onData(_controller.add)
          ..onError(_controller.addError)
          ..onDone(() => unawaited(_controller.close()))
          ..resume();
      },
      onPause: _sub.pause,
      onResume: _sub.resume,
      onCancel: _sub.cancel,
    );
  }

  final Socket _socket;
  final StreamSubscription<Uint8List> _sub;
  late final StreamController<Uint8List> _controller;

  @override
  Stream<Uint8List> get stream => _controller.stream;

  @override
  StreamSink<List<int>> get sink => _socket;

  @override
  Future<void> get done => _socket.done;

  @override
  Future<void> close() => _socket.close();

  @override
  void destroy() {
    _socket.destroy();
    unawaited(_sub.cancel());
  }

  @override
  Future<void> flush() => _socket.flush();

  @override
  String toString() => '_HandedOverSocket';
}
