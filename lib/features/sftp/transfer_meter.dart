import 'dart:collection';

/// Measures a transfer while it moves bytes: the speed now, and the time
/// spent, waiting left out.
class TransferMeter {
  TransferMeter({Duration Function()? clock, this._before = Duration.zero}) : _clock = clock ?? _elapsed;

  static final _watch = Stopwatch()..start();
  static Duration _elapsed() => _watch.elapsed;

  /// The speed is that of the last few seconds, so it follows a stall and
  /// does not jump with every packet.
  static const window = Duration(seconds: 5);
  static const _slot = Duration(milliseconds: 250);

  final Duration Function() _clock;

  /// Time spent before this meter: in an earlier run of the app.
  Duration _before;
  Duration? _since;
  final _samples = ListQueue<(Duration, int)>();

  bool get isRunning => _since != null;

  void start() {
    if (_since != null) return;
    _since = _clock();
    _samples.clear();
  }

  void stop() {
    final since = _since;
    if (since == null) return;
    _before += _clock() - since;
    _since = null;
    _samples.clear();
  }

  void add(int bytes) {
    if (_since == null || bytes <= 0) return;
    final now = _clock();
    // One sample for each quarter second, however many chunks arrive.
    if (_samples.isNotEmpty && now - _samples.last.$1 < _slot) {
      final (at, sum) = _samples.removeLast();
      _samples.add((at, sum + bytes));
    } else {
      _samples.add((now, bytes));
    }
    _trim(now);
  }

  void _trim(Duration now) {
    while (_samples.isNotEmpty && now - _samples.first.$1 > window) {
      _samples.removeFirst();
    }
  }

  /// Bytes per second over the last few seconds; 0 while nothing moves.
  double get rate {
    final since = _since;
    if (since == null) return 0;
    final now = _clock();
    _trim(now);
    if (_samples.isEmpty) return 0;
    final sum = _samples.fold(0, (s, e) => s + e.$2);
    final running = now - since;
    final span = running < window ? running : window;
    // The first packets come in a burst; half a second at least.
    final ms = span.inMilliseconds < 500 ? 500 : span.inMilliseconds;
    return sum * 1000 / ms;
  }

  /// Time spent moving bytes, over all runs.
  Duration get active => _before + (_since == null ? Duration.zero : _clock() - _since!);
}
