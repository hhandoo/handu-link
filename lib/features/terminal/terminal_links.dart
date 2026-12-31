import 'package:xterm2/xterm.dart';

/// Web addresses on the terminal's screen, found by where they are.
class TerminalLinks {
  const TerminalLinks._();

  static final _url = RegExp(r'''https?://[^\s<>"'`{}|\\^]+''', caseSensitive: false);

  /// How many screen lines a wrapped address may cover, either way from the
  /// cell asked for.
  static const _rows = 64;

  /// The address at [cell], or null. An address that wraps over several
  /// screen lines is put back together; punctuation that ends the sentence
  /// around it is left off.
  static String? at(Terminal terminal, CellOffset cell) {
    final lines = terminal.buffer.lines;
    if (cell.y < 0 || cell.y >= lines.length) return null;
    var first = cell.y;
    while (first > 0 && cell.y - first < _rows && lines[first].isWrapped) {
      first--;
    }
    // The text of the whole line, and which part of it is at the cell.
    final text = StringBuffer();
    var from = -1;
    var to = -1;
    for (var y = first; y < lines.length && y - cell.y <= _rows; y++) {
      if (y > first && !lines[y].isWrapped) break;
      final line = lines[y];
      final width = line.getTrimmedLength(terminal.viewWidth);
      for (var x = 0; x < width; x++) {
        final code = line.getCodePoint(x);
        final start = text.length;
        // The second half of a wide character holds nothing of its own.
        if (code == 0 && x > 0 && line.getWidth(x - 1) == 2) {
          if (y == cell.y && x == cell.x) return null;
          continue;
        }
        text.writeCharCode(code == 0 ? 0x20 : code);
        if (y == cell.y && x == cell.x) {
          from = start;
          to = text.length;
        }
      }
    }
    if (from < 0) return null;
    for (final match in _url.allMatches(text.toString())) {
      final url = _trim(match[0]!);
      if (from >= match.start && to <= match.start + url.length) return url;
    }
    return null;
  }

  static String _trim(String url) {
    var u = url;
    while (u.isNotEmpty) {
      final last = u[u.length - 1];
      final open = switch (last) {
        ')' => '(',
        ']' => '[',
        _ => null,
      };
      // A closing bracket belongs to the address when it was opened there.
      final unmatched = open != null && last.allMatches(u).length > open.allMatches(u).length;
      if (!unmatched && !'.,;:!?*'.contains(last)) break;
      u = u.substring(0, u.length - 1);
    }
    return u;
  }

  /// [target] as an address that may be opened from a terminal, or null.
  /// Only web pages: any output can carry a link, and other schemes start
  /// programs or open files on this computer.
  static Uri? openable(String target) {
    // Nothing the eye cannot see may be in what the user is asked about.
    if (target.length > 4096 ||
        RegExp(r'[\s\x00-\x1f\x7f-\x9f\u200b-\u200f\u2028-\u202e\u2066-\u2069]').hasMatch(target)) {
      return null;
    }
    final uri = Uri.tryParse(target);
    if (uri == null || uri.host.isEmpty) return null;
    return uri.isScheme('http') || uri.isScheme('https') ? uri : null;
  }
}
