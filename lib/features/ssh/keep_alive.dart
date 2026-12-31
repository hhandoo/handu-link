import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

/// A socket that counts what arrives, so [KeepAlive] can tell a busy line
/// from a dead one.
class CountingSocket implements SSHSocket {
  CountingSocket(this._inner);
  final SSHSocket _inner;

  /// Bytes received so far.
  int received = 0;

  @override
  late final Stream<Uint8List> stream = _inner.stream.map((data) {
    received += data.length;
    return data;
  });

  @override
  StreamSink<List<int>> get sink => _inner.sink;
  @override
  Future<void> get done => _inner.done;

  /// The SSH library waits for neither [close] nor its failure, so a server
  /// that hangs up at once would leave an unhandled "broken pipe" here. The
  /// failure itself is not lost: [done] and [stream] report it.
  @override
  Future<void> close() async {
    try {
      await _inner.close();
    } on Object {
      _inner.destroy();
    }
  }

  @override
  void destroy() => _inner.destroy();
  @override
  Future<void> flush() => _inner.flush();
  @override
  String toString() => 'CountingSocket';
}

/// Notices a server that no longer answers, as `ServerAliveInterval` and
/// `ServerAliveCountMax` do for ssh(1), and measures the round trip.
///
/// Every [interval] a request goes out unless one is still unanswered.
/// After [maxUnanswered] intervals in a row in which nothing at all arrived
/// while one was waiting, the line is dead. Anything received counts as a
/// sign of life: on a slow line the answer can sit behind a transfer. The
/// intervals are counted, not measured against the clock, so a computer
/// that slept gives the server its full time again.
///
/// Without an [interval] (keep-alive is off) one request measures the round
/// trip and nothing more is sent.
class KeepAlive {
  KeepAlive({
    required this._ping,
    required this._received,
    required this._onLatency,
    required this._onDead,
    Duration? interval,
    this.maxUnanswered = 3,
  }) {
    unawaited(_send());
    if (interval != null && interval > Duration.zero) _timer = Timer.periodic(interval, (_) => _tick());
  }

  final Future<void> Function() _ping;
  final int Function() _received;
  final void Function(Duration? latency) _onLatency;
  final void Function() _onDead;
  final int maxUnanswered;

  Timer? _timer;
  bool _waiting = false;
  bool _stopped = false;
  int _unanswered = 0;
  int _seen = 0;

  Future<void> _send() async {
    _waiting = true;
    final watch = Stopwatch()..start();
    try {
      await _ping();
      _waiting = false;
      _unanswered = 0;
      if (!_stopped) _onLatency(watch.elapsed);
    } on Object {
      // The connection ended; whoever watches it hears of that.
      _waiting = false;
    }
  }

  void _tick() {
    final received = _received();
    final quiet = received == _seen;
    _seen = received;
    if (!_waiting) {
      unawaited(_send());
      return;
    }
    if (!quiet) {
      _unanswered = 0;
      return;
    }
    _onLatency(null);
    if (++_unanswered < maxUnanswered) return;
    stop();
    _onDead();
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }
}
