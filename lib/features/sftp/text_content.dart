import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/errors/app_exception.dart';
import '../../core/utilities/format.dart';
import 'transfer_partial.dart';

/// Why a file cannot be edited here; it can still be looked at.
class NotEditable extends AppException {
  NotEditable(String reason) : super(FailureKind.unsupported, reason);
}

/// How the lines of a file end.
enum LineEnding {
  lf('LF'),
  crlf('CRLF'),
  mixed('LF and CRLF');

  const LineEnding(this.label);
  final String label;
}

/// A UTF-8 text file taken apart for editing: its text with plain line
/// breaks, and what is needed to write it back byte for byte.
class TextContent {
  TextContent._(this.text, this._ends, {required this.hasBom});

  /// The largest file that is opened.
  static const maxBytes = 1024 * 1024;

  static const _bom = [0xEF, 0xBB, 0xBF];

  /// The text as it was read, with `\n` between lines.
  final String text;
  final bool hasBom;
  final LineEnds _ends;

  LineEnding get ending => _ends.ending;

  /// Takes [bytes] apart. Throws [NotEditable] for anything that would not
  /// come back exactly as it was.
  static TextContent decode(Uint8List bytes) {
    if (bytes.length > maxBytes) throw tooLarge();
    if (bytes.contains(0)) throw NotEditable('This file is not UTF-8 text, so it is only shown, not edited.');
    final hasBom = bytes.length >= 3 && bytes[0] == _bom[0] && bytes[1] == _bom[1] && bytes[2] == _bom[2];
    final String raw;
    try {
      // Leaves the mark out by itself.
      raw = utf8.decode(bytes);
    } on FormatException {
      throw NotEditable(
        'This file is not valid UTF-8. Saving it here would damage its characters, so it is only shown, not edited.',
      );
    }
    final odd = bytes.where((b) => b < 0x20 && b != 9 && b != 10 && b != 12 && b != 13 && b != 27).length;
    if (odd * 50 > bytes.length) {
      throw NotEditable('This file looks like binary data, so it is only shown, not edited.');
    }
    final text = raw.replaceAll('\r\n', '\n');
    if (text.contains('\r')) {
      throw NotEditable(
        'This file has carriage returns inside its lines, which the editor cannot keep, so it is only shown, not edited.',
      );
    }
    final content = TextContent._(text, LineEnds.of(raw), hasBom: hasBom);
    if (!sameBytes(content.encode(text), bytes)) {
      throw NotEditable('This file cannot be written back exactly as it is, so it is only shown, not edited.');
    }
    return content;
  }

  static NotEditable tooLarge() => NotEditable(
    'This file is larger than ${formatBytes(maxBytes)}, the most that can be edited here, so it is only shown. '
    'Download it to edit it.',
  );

  /// Keeps track of an edit from [before] to [after]: in a file with both
  /// kinds of line ends, each line keeps its own.
  void edited(String before, String after) => _ends.edited(before, after);

  /// [text], the editor's text now, as the bytes of the file.
  Uint8List encode(String text) {
    final body = utf8.encode(_ends.apply(text));
    if (!hasBom) return body;
    return Uint8List(body.length + 3)
      ..setAll(0, _bom)
      ..setAll(3, body);
  }
}

/// The end of every line of a file. One kind for all of them, as almost
/// always; or, where they are mixed, one for each line, moved along as the
/// text is edited.
class LineEnds {
  LineEnds._(this._crlf, this._each, this._text);

  factory LineEnds.of(String raw) {
    final each = <bool>[];
    for (var i = raw.indexOf('\n'); i >= 0; i = raw.indexOf('\n', i + 1)) {
      each.add(i > 0 && raw.codeUnitAt(i - 1) == 0x0D);
    }
    final crlf = each.where((e) => e).length;
    final most = crlf * 2 > each.length;
    return LineEnds._(most, crlf == 0 || crlf == each.length ? null : each, raw.replaceAll('\r\n', '\n'));
  }

  /// What most lines end with, and new ones get.
  final bool _crlf;
  List<bool>? _each;

  /// The text as it was read, whose ends come back when every change to it
  /// is undone, and the ends of the texts before the last few changes of
  /// lines, for undoing (or redoing) those.
  final String _text;
  late final List<bool>? _first = _each;
  final _earlier = <(String, List<bool>)>[];
  static const _remembered = 20;

  LineEnding get ending => _each != null ? LineEnding.mixed : (_crlf ? LineEnding.crlf : LineEnding.lf);

  void edited(String before, String after) {
    final each = _each;
    if (each == null || before == after) return;
    final first = _first!;
    final shorter = before.length < after.length ? before.length : after.length;
    var start = 0;
    while (start < shorter && before.codeUnitAt(start) == after.codeUnitAt(start)) {
      start++;
    }
    var tail = 0;
    while (tail < shorter - start &&
        before.codeUnitAt(before.length - 1 - tail) == after.codeUnitAt(after.length - 1 - tail)) {
      tail++;
    }
    final line = _breaks(before, 0, start);
    final gone = _breaks(before, start, before.length - tail);
    final added = _breaks(after, start, after.length - tail);
    if (added == 0 && gone == 0) return;
    final known = after == _text ? first : _earlier.where((e) => e.$1 == after).lastOrNull?.$2;
    _earlier.add((before, each));
    if (_earlier.length > _remembered) _earlier.removeAt(0);
    // Lines typed over keep their ends, one for one.
    _each =
        known ??
        [
          ...each.take(line + math.min(gone, added)),
          for (var i = gone; i < added; i++) _crlf,
          ...each.skip(line + gone),
        ];
  }

  static int _breaks(String text, int from, int to) {
    var n = 0;
    for (var i = from; i < to; i++) {
      if (text.codeUnitAt(i) == 0x0A) n++;
    }
    return n;
  }

  String apply(String text) {
    final each = _each;
    if (each == null) return _crlf ? text.replaceAll('\n', '\r\n') : text;
    var line = 0;
    return text.replaceAllMapped('\n', (_) => each[line++] ? '\r\n' : '\n');
  }
}
