import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/core/errors/app_exception.dart';
import 'package:handu_link/features/sftp/text_diff.dart';

void main() {
  String shown(TextDiff d) => d.lines.map((l) => '${l.mark.sign}${l.text}').join('|');

  /// The most lines two texts can keep in common, the slow and sure way.
  int longestCommon(List<String> a, List<String> b) {
    final best = List.generate(a.length + 1, (_) => List.filled(b.length + 1, 0));
    for (var i = 1; i <= a.length; i++) {
      for (var j = 1; j <= b.length; j++) {
        best[i][j] = a[i - 1] == b[j - 1] ? best[i - 1][j - 1] + 1 : max(best[i - 1][j], best[i][j - 1]);
      }
    }
    return best[a.length][b.length];
  }

  test('a changed line is removed and added between the ones that stay, each with its numbers', () {
    final d = diffTexts('one\ntwo\nthree\n', 'one\n2\nthree\nfour\n');
    expect(shown(d), ' one|-two|+2| three|+four');
    expect([for (final l in d.lines) (l.before, l.after)], [(1, 1), (2, null), (null, 2), (3, 3), (null, 4)]);
    expect((d.removed, d.added, d.isExact, d.note), (1, 2, true, null));
  });

  test('empty and equal texts', () {
    expect(diffTexts('', '').lines, isEmpty);
    expect(shown(diffTexts('', 'a\nb')), '+a|+b');
    expect(shown(diffTexts('a\nb', '')), '-a|-b');
    expect(shown(diffTexts('a\nb', 'a\nb')), ' a| b');
  });

  test('it leads from one text to the other with the fewest changes', () {
    final random = Random(7);
    for (var round = 0; round < 400; round++) {
      List<String> text() => [for (var i = random.nextInt(14); i > 0; i--) 'abcd'[random.nextInt(4)]];
      final a = text(), b = text();
      final d = diffTexts(a.join('\n'), b.join('\n'));
      String side(DiffMark other) => [
        for (final l in d.lines)
          if (l.mark != other) l.text,
      ].join('\n');
      expect(side(DiffMark.added), a.join('\n'));
      expect(side(DiffMark.removed), b.join('\n'));
      expect(d.removed + d.added, a.length + b.length - 2 * longestCommon(a, b), reason: '$a → $b');
    }
  });

  test('texts with too little in common are still shown whole, and said to be so', () {
    final a = [for (var i = 0; i < 300; i++) 'a$i'], b = [for (var i = 0; i < 300; i++) 'b$i'];
    final d = diffTexts(['top', ...a, 'end'].join('\n'), ['top', ...b, 'end'].join('\n'), maxEdits: 100);
    expect(d.isExact, isFalse);
    expect((d.removed, d.added, d.lines.length), (300, 300, 602));
    expect((d.lines.first.text, d.lines.last.text), ('top', 'end'));
  });

  test('a megabyte of short lines on each side is compared within seconds', () {
    final a = [for (var i = 0; i < 150000; i++) '${i % 997}'];
    final b = [...a]
      ..removeRange(1000, 1200)
      ..insertAll(90000, ['new', 'newer']);
    final watch = Stopwatch()..start();
    final d = diffTexts(a.join('\n'), b.join('\n'));
    expect((d.removed, d.added), (200, 2));
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
  });

  test('line ends are told of, as the lines look alike', () {
    expect(diffTexts('a\r\nb\r\n', 'a\nb\n').note, contains('CRLF'));
    expect(diffTexts('a\nb\n', 'a\nb').note, contains('only the line ends'));
    expect(diffTexts('a\n', 'a\n').note, isNull);
  });

  test('a byte order mark in one file only is told of, as no line shows it', () {
    final bom = Uint8List.fromList([0xEF, 0xBB, 0xBF, ...utf8.encode('a\nb\n')]);
    final diff = diffTexts(diffText(bom, 'a'), diffText(utf8.encode('a\nb\n'), 'b'));
    expect((diff.removed, diff.added), (0, 0));
    expect(diff.note, contains('byte order mark'));
    expect(diffTexts(diffText(bom, 'a'), diffText(bom, 'b')).note, isNull);
  });

  test('control characters cannot disguise a line', () {
    expect(diffTexts('a\u202Eb\x1b[2J', '').lines.single.text, 'a?b?[2J');
  });

  test('only UTF-8 text of up to a megabyte is taken', () {
    expect(diffText(utf8.encode('grün\n'), 'a'), 'grün\n');
    void refused(List<int> bytes, String why) => expect(
      () => diffText(Uint8List.fromList(bytes), 'a.bin'),
      throwsA(isA<AppException>().having((e) => e.message, 'message', contains(why))),
    );
    refused([0x67, 0x72, 0xFC, 0x6E], 'not UTF-8');
    refused([65, 0, 66], 'not UTF-8');
    refused(List.filled(maxDiffBytes + 1, 65), 'too large');
  });
}
