import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:handu_link/features/sftp/text_content.dart';

void main() {
  Uint8List b(List<int> bytes) => Uint8List.fromList(bytes);
  Uint8List u(String s) => utf8.encode(s);
  const bom = [0xEF, 0xBB, 0xBF];

  test('a file that was not changed comes back byte for byte', () {
    for (final bytes in [
      b([]),
      u('one line, no end'),
      u('a\nb\n'),
      u('a\r\nb\r\n'),
      u('a\r\nb'),
      u('\n\n\n'),
      u('a\r\nb\nc\r\n\nd'),
      b([...bom, ...u('mark\r\n')]),
      // A second mark belongs to the text.
      b([...bom, ...bom, ...u('x')]),
      b(bom),
      u('grüße 日本 🎉\ttab \u001b[31m\n'),
    ]) {
      final content = TextContent.decode(bytes);
      expect(content.text, isNot(contains('\r')));
      expect(content.encode(content.text), bytes);
    }
  });

  test('new lines get the ends of the file, and the mark stays', () {
    final crlf = TextContent.decode(b([...bom, ...u('a\r\nb\r\n')]));
    expect((crlf.hasBom, crlf.ending), (true, LineEnding.crlf));
    expect(crlf.encode('a\nnew\nb\n'), [...bom, ...u('a\r\nnew\r\nb\r\n')]);
    final lf = TextContent.decode(u('a\nb'));
    expect((lf.hasBom, lf.ending), (false, LineEnding.lf));
    expect(lf.encode('a\nb\n'), u('a\nb\n'));
  });

  test('with mixed ends, each line keeps its own while others are edited', () {
    var text = '';
    late TextContent content;
    void open(String raw) {
      content = TextContent.decode(u(raw));
      text = content.text;
    }

    void edit(String to) {
      content.edited(text, to);
      text = to;
    }

    open('a\r\nb\nc\r\nd\ne\r\n');
    expect(content.ending, LineEnding.mixed);
    edit('a!\nb\nc\nd\ne\n');
    expect(utf8.decode(content.encode(text)), 'a!\r\nb\nc\r\nd\ne\r\n');
    edit('a!\nb\nd\ne\n');
    expect(utf8.decode(content.encode(text)), 'a!\r\nb\nd\ne\r\n', reason: 'the end went with its line');
    edit('a!\nb\nd\nnew\ne\n');
    expect(utf8.decode(content.encode(text)), 'a!\r\nb\nd\nnew\r\ne\r\n', reason: 'most lines end with CRLF');
    edit('');
    edit('x\ny');
    expect(utf8.decode(content.encode(text)), 'x\r\ny');
  });

  test('undoing gives lines the ends they had', () {
    const raw = 'a\r\nb\nc\r\nd\ne\r\n';
    final content = TextContent.decode(u(raw));
    final states = ['a\nb\nc\nd\ne\n', 'a\nb\nc\nd!\ne\n', 'a\nc\nd!\ne\n', 'a\n'];
    final written = <String>[];
    for (var i = 0; i < states.length; i++) {
      if (i > 0) content.edited(states[i - 1], states[i]);
      written.add(utf8.decode(content.encode(states[i])));
    }
    for (var i = states.length - 1; i > 0; i--) {
      content.edited(states[i], states[i - 1]);
      expect(utf8.decode(content.encode(states[i - 1])), written[i - 1]);
    }
    expect(written.first, raw);
  });

  test('what could not be kept exactly is refused', () {
    void refused(List<int> bytes, String why) =>
        expect(() => TextContent.decode(b(bytes)), throwsA(isA<NotEditable>()), reason: why);
    refused(latin1.encode('grün'), 'Latin-1');
    refused([0xFF, 0xFE, 0x61, 0x00], 'UTF-16');
    refused([0x61, 0x00, 0x62], 'a NUL byte');
    refused([0xC0, 0xAF], 'an overlong form');
    refused([0xED, 0xA0, 0x80], 'half of a surrogate pair');
    refused(List.filled(100, 1), 'control characters');
    refused(utf8.encode('old\rmac\r'), 'lone carriage returns');
    refused(utf8.encode('a\r\r\nb'), 'one of them before a line end');
    refused(List.filled(TextContent.maxBytes + 1, 0x61), 'too large');
    expect(TextContent.decode(b(List.filled(TextContent.maxBytes, 0x61))).text, hasLength(TextContent.maxBytes));
  });
}
