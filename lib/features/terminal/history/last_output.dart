import 'package:xterm2/xterm.dart';

/// Follows where the output of the last command starts and ends on the main
/// screen, for "Copy last output".
///
/// Only two things count as known:
/// * **Shell marks** (OSC 133): output runs from `C` to `D` or the next `A`.
/// * **The same prompt again**: output runs from the line after Enter to the
///   next line that starts with exactly the prompt the command was typed at.
///   A prompt with no letter or digit in it (`$ `, `❯ `) does not count: it
///   may be the last line of a longer one, which would be copied as output.
class LastOutputTracker {
  LastOutputTracker(this.terminal);

  final Terminal terminal;

  _Place? _start;
  _Output? _last;
  bool _running = false;
  TerminalSemanticPromptContent? _content;

  /// The prompt that ends the running command, without shell marks.
  String? waitingFor;

  static final _word = RegExp(r'[\p{L}\p{N}]', unicode: true);

  /// The output of the last finished command, or null when it is unknown,
  /// empty, or no longer all there (cleared, or older than the scrollback).
  String? get text => _last?.read(terminal);

  void onMark(TerminalSemanticPromptState state) {
    final before = _content;
    _content = state.content;
    if (state.content != TerminalSemanticPromptContent.output) {
      if (_running) _end(terminal.buffer.cursorX, terminal.buffer.absoluteCursorY);
      return;
    }
    if (_running) {
      // The second output mark is `D`, the command's end.
      _end(terminal.buffer.cursorX, terminal.buffer.absoluteCursorY);
    } else if (before == TerminalSemanticPromptContent.input) {
      _begin(terminal.buffer.cursorX, terminal.buffer.absoluteCursorY);
    }
  }

  /// Enter ran a command whose last line is [line], typed at [prompt].
  void beginAfter(int line, {required String prompt}) {
    clear();
    if (!_word.hasMatch(prompt)) return;
    // The line after it may not exist yet, so the command's own is kept.
    _start = _Place.at(terminal.buffer, 0, line, linesAfter: 1);
    _running = true;
    waitingFor = prompt;
  }

  void endBefore(int line) => _end(0, line);

  void _begin(int x, int y) {
    clear();
    _start = _Place.at(terminal.buffer, x, y);
    _running = true;
  }

  void _end(int x, int y) {
    final start = _start;
    _start = null;
    _running = false;
    waitingFor = null;
    if (start == null) return;
    final output = _Output(start, _Place.at(terminal.buffer, x, y));
    if (output.freeze(terminal)) {
      _last?.dispose();
      _last = output;
    } else {
      output.dispose();
    }
  }

  /// The shell is gone, so the running command's output has no known end.
  void abandon() {
    _start?.dispose();
    _start = null;
    _running = false;
    _content = null;
    waitingFor = null;
  }

  void clear() {
    _start?.dispose();
    _start = null;
    _last?.dispose();
    _last = null;
    _running = false;
    waitingFor = null;
  }

  void dispose() => clear();
}

/// A place on the main screen that moves with its line. As in
/// CommandCapture, the anchor is at the line's first cell, which survives
/// edits further right.
class _Place {
  _Place(this.anchor, this.x, this.linesAfter);

  factory _Place.at(Buffer buffer, int x, int y, {int linesAfter = 0}) =>
      _Place(buffer.createAnchor(0, y), x, linesAfter);

  final CellAnchor anchor;
  final int x;
  final int linesAfter;

  bool valid(Buffer buffer) => anchor.attached && buffer.ownsAnchor(anchor);
  int get y => anchor.y + linesAfter;
  void dispose() => anchor.dispose();
}

class _Output {
  _Output(this.start, this.end);
  final _Place start;
  final _Place end;

  /// The first and last line of the text when the command ended. A screen
  /// cleared and written over keeps its lines, so places alone would then
  /// point at other text.
  String _first = '';
  String _final = '';
  int _lines = 0;

  bool freeze(Terminal terminal) {
    final text = _text(terminal);
    if (text == null) return false;
    _first = _firstLine(text);
    _final = _lastLine(text);
    _lines = '\n'.allMatches(text).length;
    return true;
  }

  String? read(Terminal terminal) {
    final text = _text(terminal);
    if (text == null || _firstLine(text) != _first || _lastLine(text) != _final) return null;
    return '\n'.allMatches(text).length == _lines ? text : null;
  }

  String? _text(Terminal terminal) {
    final buffer = terminal.mainBuffer;
    if (!start.valid(buffer) || !end.valid(buffer)) return null;
    final from = CellOffset(start.x, start.y);
    final to = CellOffset(end.x, end.y);
    if (!from.isBefore(to)) return null;
    final text = buffer.getText(BufferRangeLine(from, to)).split('\n').map((l) => l.trimRight()).join('\n').trimRight();
    return text.trim().isEmpty ? null : text;
  }

  static String _firstLine(String text) => text.split('\n').first;
  static String _lastLine(String text) => text.substring(text.lastIndexOf('\n') + 1);

  void dispose() {
    start.dispose();
    end.dispose();
  }
}
