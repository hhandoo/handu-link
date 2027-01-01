import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:xterm2/xterm.dart';

/// Where [TerminalMarkMode.move] goes.
enum MarkMove { left, right, up, down, wordLeft, wordRight, lineStart, lineEnd, pageUp, pageDown, top, bottom }

/// Selecting text with the keyboard. While active the terminal's keys move
/// one end of the selection instead of going to the shell; the other end
/// stays where it started, or where Space put it. No Shift is needed.
///
/// Both ends are cells, and both are part of the selection, so it also
/// shows where the moving end is. They are kept as anchors, which follow
/// their lines while the shell goes on printing.
class TerminalMarkMode extends ChangeNotifier {
  TerminalMarkMode(this._terminal, this._controller);

  final Terminal _terminal;
  final TerminalController _controller;

  CellAnchor? _start;
  CellAnchor? _end;

  /// The column Up and Down keep to, past shorter lines.
  int _column = 0;
  bool _selecting = false;
  bool _disposed = false;

  bool get active => _start != null;

  /// Copies what is selected and leaves. Set by the terminal's view.
  VoidCallback? onCopy;

  /// The line the moving end is on, to scroll it into view.
  int? get line => (_end?.attached ?? false) ? _end!.y : null;

  Buffer get _buffer => _terminal.buffer;

  /// The last line with something on it, or the cursor's when that is lower:
  /// below it there is nothing to select.
  int get _lastLine {
    final lines = _buffer.lines;
    var y = lines.length - 1;
    while (y > _buffer.absoluteCursorY && lines[y].getText().trim().isEmpty) {
      y--;
    }
    return y;
  }

  /// Starts at the cursor, or at the end of what is already selected.
  void start() {
    if (_disposed || active) return;
    final selected = _controller.selection?.normalized;
    final width = _terminal.viewWidth;
    if (selected != null && !selected.isCollapsed && selected is BufferRangeLine) {
      final end = selected.end.x > 0
          ? CellOffset(selected.end.x - 1, selected.end.y)
          : CellOffset(width - 1, math.max(0, selected.end.y - 1));
      _place(selected.begin, end);
    } else {
      final cursor = CellOffset(_buffer.cursorX.clamp(0, width - 1), _buffer.absoluteCursorY);
      _place(cursor, cursor);
    }
    _column = _end!.x;
    _controller.addListener(_onSelection);
    _show();
  }

  /// Leaves; [clear] also drops the selection.
  void stop({bool clear = true}) {
    if (!active) return;
    _controller.removeListener(_onSelection);
    _drop();
    if (clear) _controller.clearSelection();
    if (!_disposed) notifyListeners();
  }

  /// Puts the fixed end where the moving one is, and starts over from there.
  void startHere() {
    final end = _offset(_end);
    if (end == null) return;
    _place(end, end);
    _show();
  }

  void move(MarkMove to) {
    final at = _offset(_end);
    final start = _offset(_start);
    if (at == null || start == null) {
      stop();
      return;
    }
    final width = _terminal.viewWidth;
    final last = _lastLine;
    final page = math.max(1, _terminal.viewHeight - 1);
    CellOffset row(int y) => CellOffset(_column.clamp(0, width - 1), y.clamp(0, last));
    final next = switch (to) {
      MarkMove.left => _left(at),
      MarkMove.right => _right(at, last),
      MarkMove.up => row(at.y - 1),
      MarkMove.down => row(at.y + 1),
      MarkMove.pageUp => row(at.y - page),
      MarkMove.pageDown => row(at.y + page),
      MarkMove.wordLeft => _word(at, last, forward: false),
      MarkMove.wordRight => _word(at, last, forward: true),
      MarkMove.lineStart => CellOffset(0, at.y),
      MarkMove.lineEnd => CellOffset(math.max(0, _buffer.lines[at.y].getTrimmedLength(width) - 1), at.y),
      MarkMove.top => const CellOffset(0, 0),
      MarkMove.bottom => CellOffset(math.max(0, _buffer.lines[last].getTrimmedLength(width) - 1), last),
    };
    if (to != MarkMove.up && to != MarkMove.down && to != MarkMove.pageUp && to != MarkMove.pageDown) {
      _column = next.x;
    }
    _place(start, next);
    _show();
  }

  CellOffset _left(CellOffset at) {
    if (at.x > 0) return CellOffset(at.x - (_isWideTail(at.x - 1, at.y) ? 2 : 1), at.y);
    if (at.y == 0) return at;
    return CellOffset(math.max(0, _buffer.lines[at.y - 1].getTrimmedLength() - 1), at.y - 1);
  }

  CellOffset _right(CellOffset at, int last) {
    final step = math.max(1, _buffer.lines[at.y].getWidth(at.x));
    // Not through the empty space after the text of a line.
    final end = _buffer.lines[at.y].getTrimmedLength();
    if (at.x + step < math.min(_terminal.viewWidth, math.max(end, 1))) return CellOffset(at.x + step, at.y);
    return at.y < last ? CellOffset(0, at.y + 1) : at;
  }

  /// The second cell of a character two cells wide.
  bool _isWideTail(int x, int y) => x > 0 && _buffer.lines[y].getWidth(x - 1) == 2;

  /// Forward to the last cell of the next word, or back to the first cell of
  /// the one before, as word movement does in an editor with a selection.
  CellOffset _word(CellOffset at, int last, {required bool forward}) {
    CellOffset next(CellOffset o) => forward ? _right(o, last) : _left(o);
    var o = next(at);
    while (o != at && !_isWord(o)) {
      final n = next(o);
      if (n == o) return o;
      o = n;
    }
    while (true) {
      final n = next(o);
      if (n == o || !_isWord(n) || (n.y != o.y && !_joined(math.max(n.y, o.y)))) return o;
      o = n;
    }
  }

  bool _joined(int y) => _buffer.lines[y].isWrapped;

  bool _isWord(CellOffset o) {
    final c = _buffer.lines[o.y].getCodePoint(o.x);
    // Paths and names stay whole; quotes, brackets and operators end a word.
    return c > 0x20 && !'"\'`()[]{}<>|;,&='.runes.contains(c);
  }

  void _place(CellOffset start, CellOffset end) {
    _drop();
    _start = _buffer.createAnchorFromOffset(start);
    _end = _buffer.createAnchorFromOffset(end);
  }

  void _drop() {
    _start?.dispose();
    _end?.dispose();
    _start = _end = null;
  }

  CellOffset? _offset(CellAnchor? anchor) => anchor != null && _buffer.ownsAnchor(anchor) ? anchor.offset : null;

  void _show() {
    final start = _offset(_start);
    final end = _offset(_end);
    if (start == null || end == null) return;
    final (from, to) = end.isBefore(start) ? (end, start) : (start, end);
    // The range ends before its last cell; a wide character takes two.
    final after = to.x + math.max<int>(1, _buffer.lines[to.y].getWidth(to.x));
    _selecting = true;
    _controller.setSelection(
      _buffer.createAnchorFromOffset(from),
      _buffer.createAnchor(math.min(after, _terminal.viewWidth), to.y),
      mode: SelectionMode.line,
    );
    _selecting = false;
    notifyListeners();
  }

  /// A click, another screen or cleared output took the selection away.
  void _onSelection() {
    if (_selecting || !active || _controller.selection != null) return;
    stop(clear: false);
  }

  /// What [event] does here, or null for a key without a meaning in this
  /// mode. The keys that copy and leave are the caller's.
  static MarkMove? moveFor(KeyEvent event, {required bool control, required bool meta, required bool alt}) {
    final word = control || alt;
    return switch (event.logicalKey) {
      LogicalKeyboardKey.arrowLeft => meta ? MarkMove.lineStart : (word ? MarkMove.wordLeft : MarkMove.left),
      LogicalKeyboardKey.arrowRight => meta ? MarkMove.lineEnd : (word ? MarkMove.wordRight : MarkMove.right),
      LogicalKeyboardKey.arrowUp => meta ? MarkMove.top : MarkMove.up,
      LogicalKeyboardKey.arrowDown => meta ? MarkMove.bottom : MarkMove.down,
      LogicalKeyboardKey.home => control ? MarkMove.top : MarkMove.lineStart,
      LogicalKeyboardKey.end => control ? MarkMove.bottom : MarkMove.lineEnd,
      LogicalKeyboardKey.pageUp => MarkMove.pageUp,
      LogicalKeyboardKey.pageDown => MarkMove.pageDown,
      _ => null,
    };
  }

  /// A key from the key bar or an on-screen keyboard. True while active:
  /// like a real key, it does its work here or nothing.
  bool type(TerminalKey key, {required bool word, String? text}) {
    if (!active) return false;
    final to = switch (key) {
      TerminalKey.arrowLeft => word ? MarkMove.wordLeft : MarkMove.left,
      TerminalKey.arrowRight => word ? MarkMove.wordRight : MarkMove.right,
      TerminalKey.arrowUp => MarkMove.up,
      TerminalKey.arrowDown => MarkMove.down,
      TerminalKey.home => word ? MarkMove.top : MarkMove.lineStart,
      TerminalKey.end => word ? MarkMove.bottom : MarkMove.lineEnd,
      TerminalKey.pageUp => MarkMove.pageUp,
      TerminalKey.pageDown => MarkMove.pageDown,
      _ => null,
    };
    if (to != null) {
      move(to);
    } else if (key == TerminalKey.escape) {
      stop();
    } else if (key == TerminalKey.enter || text == '\r' || text == '\n') {
      onCopy?.call();
    } else if (text == ' ') {
      startHere();
    }
    return true;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _controller.removeListener(_onSelection);
    _drop();
    super.dispose();
  }
}
