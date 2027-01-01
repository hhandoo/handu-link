import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../../core/errors/app_exception.dart';
import '../../core/utilities/format.dart';

enum DiffMark {
  same(' '),
  removed('-'),
  added('+');

  const DiffMark(this.sign);
  final String sign;
}

/// A line of the comparison with its number on each side, from 1.
class DiffLine {
  const DiffLine(this.mark, this.text, {this.before, this.after});
  final DiffMark mark;
  final String text;
  final int? before;
  final int? after;
}

class TextDiff {
  const TextDiff(this.lines, {this.isExact = true, this.note});
  final List<DiffLine> lines;

  /// False when the texts differ too much to match line by line: a stretch
  /// is then shown as all removed and all added.
  final bool isExact;

  /// A difference the lines do not show.
  final String? note;

  int get removed => lines.where((l) => l.mark == DiffMark.removed).length;
  int get added => lines.where((l) => l.mark == DiffMark.added).length;
}

/// The largest file that is compared as text.
const maxDiffBytes = 1024 * 1024;

/// The text in [bytes] of the file called [name]. Refuses what is too large
/// or not UTF-8, as a comparison of something made up would mislead.
String diffText(Uint8List bytes, String name) {
  final shown = '"${printable(name)}"';
  if (bytes.length > maxDiffBytes) {
    throw AppException(
      FailureKind.validation,
      '$shown is larger than ${formatBytes(maxDiffBytes)}, too large to compare as text.',
    );
  }
  try {
    // Decoding drops a byte order mark, and files that differ in it alone
    // would seem to be the same.
    final marked = bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF;
    if (!bytes.contains(0)) return '${marked ? _bom : ''}${utf8.decode(bytes)}';
  } on FormatException {
    // Said below.
  }
  throw AppException(FailureKind.validation, '$shown is not UTF-8 text, so it cannot be compared line by line.');
}

const _bom = '\uFEFF';

/// What it takes to turn [before] into [after], line by line, with the
/// fewest lines changed (Myers' algorithm). [maxEdits] bounds the time and
/// memory that takes for texts with little in common.
TextDiff diffTexts(String before, String after, {int maxEdits = 2000}) {
  if (before.startsWith(_bom) != after.startsWith(_bom)) {
    String bare(String text) => text.startsWith(_bom) ? text.substring(1) : text;
    final diff = diffTexts(bare(before), bare(after), maxEdits: maxEdits);
    return TextDiff(
      diff.lines,
      isExact: diff.isExact,
      note: ['Only one of the files begins with a byte order mark.', ?diff.note].join(' '),
    );
  }
  final a = const LineSplitter().convert(before), b = const LineSplitter().convert(after);
  // Numbers compare faster than lines.
  final ids = <String, int>{};
  Int32List number(List<String> lines) =>
      Int32List.fromList([for (final l in lines) ids.putIfAbsent(l, () => ids.length)]);
  final x = number(a), y = number(b);
  var start = 0;
  while (start < x.length && start < y.length && x[start] == y[start]) {
    start++;
  }
  var endA = x.length, endB = y.length;
  while (endA > start && endB > start && x[endA - 1] == y[endB - 1]) {
    endA--;
    endB--;
  }
  final marks = _myers(Int32List.sublistView(x, start, endA), Int32List.sublistView(y, start, endB), maxEdits);
  final middle =
      marks ?? [...List.filled(endA - start, DiffMark.removed), ...List.filled(endB - start, DiffMark.added)];
  final lines = <DiffLine>[];
  var i = 0, j = 0;
  void add(DiffMark mark) {
    lines.add(switch (mark) {
      DiffMark.same => DiffLine(mark, _shown(a[i]), before: i + 1, after: j + 1),
      DiffMark.removed => DiffLine(mark, _shown(a[i]), before: i + 1),
      DiffMark.added => DiffLine(mark, _shown(b[j]), after: j + 1),
    });
    if (mark != DiffMark.added) i++;
    if (mark != DiffMark.removed) j++;
  }

  for (var n = 0; n < start; n++) {
    add(DiffMark.same);
  }
  middle.forEach(add);
  while (i < a.length) {
    add(DiffMark.same);
  }
  return TextDiff(
    lines,
    isExact: marks != null,
    note: _note(before, after, alike: start == endA && start == endB),
  );
}

/// Without control characters, which would hide or reorder what is there.
String _shown(String line) => printable(line.replaceAll('\t', '    '));

String? _note(String before, String after, {required bool alike}) {
  if (before == after) return null;
  final crlf = (before.contains('\r\n'), after.contains('\r\n'));
  if (crlf.$1 != crlf.$2) return 'The line ends differ: Windows (CRLF) in one file, Unix (LF) in the other.';
  return alike ? 'The lines are the same; only the line ends differ.' : null;
}

/// The marks that lead from [a] to [b], or null when it takes more than
/// [maxEdits] lines or too long to find out.
List<DiffMark>? _myers(Int32List a, Int32List b, int maxEdits) {
  final n = a.length, m = b.length;
  final limit = min(n + m, maxEdits);
  // reach[k]: how far into [a] the furthest path on diagonal k (x - y) gets.
  final reach = Int32List(2 * limit + 3);
  final mid = limit + 1;
  final trace = <Int32List>[];
  var steps = 0;
  for (var d = 0; d <= limit; d++) {
    trace.add(Int32List.fromList(Int32List.sublistView(reach, mid - d - 1, mid + d + 2)));
    for (var k = -d; k <= d; k += 2) {
      final down = k == -d || (k != d && reach[mid + k - 1] < reach[mid + k + 1]);
      var x = down ? reach[mid + k + 1] : reach[mid + k - 1] + 1;
      var y = x - k;
      while (x < n && y < m && a[x] == b[y]) {
        x++;
        y++;
        steps++;
      }
      reach[mid + k] = x;
      if (x >= n && y >= m) return _backtrack(trace, n, m);
    }
    // Texts of a few lines repeated over and over.
    if (steps > 200 * 1000 * 1000) return null;
  }
  return null;
}

List<DiffMark> _backtrack(List<Int32List> trace, int n, int m) {
  final marks = <DiffMark>[];
  var x = n, y = m;
  for (var d = trace.length - 1; d >= 0; d--) {
    final reach = trace[d];
    final mid = d + 1;
    final k = x - y;
    final down = k == -d || (k != d && reach[mid + k - 1] < reach[mid + k + 1]);
    final fromK = down ? k + 1 : k - 1;
    final fromX = d == 0 ? 0 : reach[mid + fromK];
    final fromY = d == 0 ? 0 : fromX - fromK;
    while (x > fromX && y > fromY) {
      marks.add(DiffMark.same);
      x--;
      y--;
    }
    if (d == 0) break;
    marks.add(down ? DiffMark.added : DiffMark.removed);
    x = fromX;
    y = fromY;
  }
  return marks.reversed.toList();
}
