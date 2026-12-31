import 'package:path/path.dart' as p;

import '../../domain/entities/app_settings.dart';
import 'file_source.dart';

/// Compares names the way people count: `file2` before `file10`, letter
/// case ignored. Names that differ only in case or leading zeros keep a
/// fixed order.
int naturalCompare(String a, String b) {
  final x = a.toLowerCase();
  final y = b.toLowerCase();
  var i = 0;
  var j = 0;
  while (i < x.length && j < y.length) {
    if (_isDigit(x, i) && _isDigit(y, j)) {
      final (iFrom, iTo) = _number(x, i);
      final (jFrom, jTo) = _number(y, j);
      // Without its zeros, the longer number is the larger one.
      final byLength = (iTo - iFrom).compareTo(jTo - jFrom);
      if (byLength != 0) return byLength;
      final byDigits = x.substring(iFrom, iTo).compareTo(y.substring(jFrom, jTo));
      if (byDigits != 0) return byDigits;
      i = iTo;
      j = jTo;
    } else {
      final c = x.codeUnitAt(i).compareTo(y.codeUnitAt(j));
      if (c != 0) return c;
      i++;
      j++;
    }
  }
  final rest = (x.length - i).compareTo(y.length - j);
  return rest != 0 ? rest : a.compareTo(b);
}

bool _isDigit(String s, int i) {
  final c = s.codeUnitAt(i);
  return c >= 0x30 && c <= 0x39;
}

/// Where the digits at [i] start, leading zeros left out, and end.
(int, int) _number(String s, int i) {
  var from = i;
  while (from < s.length && s.codeUnitAt(from) == 0x30) {
    from++;
  }
  var to = from;
  while (to < s.length && _isDigit(s, to)) {
    to++;
  }
  return (from, to);
}

/// The type a file is sorted by: its extension, lower case.
String fileType(FileEntry e) => p.posix.extension(e.name).toLowerCase();

/// [entries] in the chosen order. Folders come first either way round, and
/// entries that tie, or whose size or date is not known, go by name.
List<FileEntry> sortEntries(Iterable<FileEntry> entries, FileSortKey key, {bool descending = false}) {
  int byKey(FileEntry a, FileEntry b) => switch (key) {
    FileSortKey.name => naturalCompare(a.name, b.name),
    FileSortKey.size => (a.size ?? -1).compareTo(b.size ?? -1),
    FileSortKey.modified => (a.modified?.millisecondsSinceEpoch ?? -1).compareTo(
      b.modified?.millisecondsSinceEpoch ?? -1,
    ),
    FileSortKey.type => a.isDirectory ? 0 : fileType(a).compareTo(fileType(b)),
  };
  return entries.toList()..sort((a, b) {
    if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
    final c = byKey(a, b);
    if (c != 0) return descending ? -c : c;
    return naturalCompare(a.name, b.name);
  });
}
